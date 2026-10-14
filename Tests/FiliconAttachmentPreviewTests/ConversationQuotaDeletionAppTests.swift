import Foundation
import AppKit
import SwiftUI
import Vision
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconProviderKit
import CSQLite
@testable import Filicon

private final class DeletionQuotaBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let root: URL
    private var armed: (String, StorageQuotaFaultPoint)?
    private var entered = false
    private var expired = false
    init(root: URL) { self.root = root }
    var isWaiting: Bool { lock.withLock { entered } }
    var timedOut: Bool { lock.withLock { expired } }
    func arm(_ id: UUID, point: StorageQuotaFaultPoint) { lock.withLock { armed = (id.uuidString, point) } }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        struct State: Decodable {
            let records: [String: StorageQuotaRecord]
            let reservations: [UUID: StorageQuotaReservation]
        }
        let shouldWait = try lock.withLock {
            guard let (key, expected) = armed, point == expected else { return false }
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            let state = try decoder.decode(State.self,
                from: Data(contentsOf: root.appending(path: "quota/storage-quota-v1.json")))
            let records = Array(state.records.values) + state.reservations.values.map(\.record)
            guard records.contains(where: { $0.scope == "conversation" && $0.key == key && $0.generation == 2 }) else { return false }
            armed = nil; entered = true
            return true
        }
        if shouldWait, release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
    }
    func open() { release.signal() }
}

private final class DeletionRecoveryQuotaFault: @unchecked Sendable {
    private enum Action { case fail, hold }
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var armed: (StorageQuotaFaultPoint, Action)?
    private var hits = 0
    private var waiting = false
    private var expired = false
    var count: Int { lock.withLock { hits } }
    var isWaiting: Bool { lock.withLock { waiting } }
    var timedOut: Bool { lock.withLock { expired } }
    func arm(_ point: StorageQuotaFaultPoint) { lock.withLock { armed = (point, .fail) } }
    func hold(_ point: StorageQuotaFaultPoint) { lock.withLock { armed = (point, .hold) } }
    func open() { release.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let action: Action? = lock.withLock {
            guard let (expected, action) = armed, expected == point else { return nil }
            armed = nil; hits += 1
            if action == .hold { waiting = true }
            return action
        }
        if action == .fail { throw CocoaError(.fileWriteUnknown) }
        if action == .hold, release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

@Suite("Conversation deletion quota recovery", .serialized, .timeLimit(.minutes(1)))
@MainActor struct ConversationQuotaDeletionAppTests {
    private struct LedgerSnapshot: Decodable {
        let records: [String: StorageQuotaRecord]
        let reservations: [UUID: StorageQuotaReservation]
    }
    private func snapshot(_ root: URL) throws -> LedgerSnapshot {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(LedgerSnapshot.self,
            from: Data(contentsOf: root.appending(path: "quota/storage-quota-v1.json")))
    }
    private func eventually(_ predicate: () async throws -> Bool) async throws -> Bool {
        for _ in 0..<400 {
            if try await predicate() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private struct RecoveryFixture {
        let root: URL
        let store: ConversationStore
        let model: AppModel
        let original: Conversation
        let peer: Conversation
    }
    private func recoveryFixture(bound: Bool, retainPeer: Bool = true,
                                 fault: DeletionRecoveryQuotaFault = .init()) async throws -> RecoveryFixture {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-deletion-recovery-tests/\(UUID())", directoryHint: .isDirectory)
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original deletion target", messages: [
            .init(role: .user, text: "Original accepted human input", createdAt: date),
            .init(role: .assistant, text: "Original completed reply", createdAt: date,
                transcriptCards: [.init(lifecycle: .approved, createdAt: date, updatedAt: date,
                    payload: .autoReview(.init(reviewID: "deletion-recovery-review", title: "Original accepted decision")))])
        ], updatedAt: date)
        if bound { original.agentBinding = .init(accountID: "local", agentID: UUID()) }
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Unrelated retained history", messages: [
            .init(role: .user, text: "Unrelated accepted input", createdAt: date),
            .init(role: .assistant, text: "Unrelated completed result", createdAt: date)
        ], updatedAt: date)
        let values = [original] + (retainPeer ? [peer] : [])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save(values, activityAt: date)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.registry.register(FakeProvider())
        model.conversations = values
        await model.reconcileQuota()
        return .init(root: root, store: store, model: model, original: original, peer: peer)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterRemovePersist], [false, true])
    func nativeDeletionErrorShowsActualUsageAndRetryClearsIt(point: StorageQuotaFaultPoint, bound: Bool) async throws {
        let fault = DeletionRecoveryQuotaFault(), f = try await recoveryFixture(bound: bound, fault: fault)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try snapshot(f.root)
        let peerCharge = try #require(before.records.values.first { $0.key == f.peer.id.uuidString })
        fault.arm(point)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.errorMessage != nil })
        #expect(fault.count == 1)
        #expect(!f.model.conversations.contains { $0.id == f.original.id })
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        let failedLedger = try StorageQuotaLedger.live(dataRoot: f.root)
        let failedUsage = await failedLedger.usage()
        expectNoDifference(f.model.quotaUsage, failedUsage)
        let target = await failedLedger.record(scope: "conversation", key: f.original.id.uuidString)
        #expect((target == nil) == (point == .afterRemovePersist))

        f.model.deleteConversation(id: f.original.id)
        #expect(try await eventually {
            let rows = try snapshot(f.root)
            return !rows.records.values.contains { $0.key == f.original.id.uuidString } && rows.reservations.isEmpty
        })
        #expect(try await eventually { f.model.errorMessage == nil }, "A successful retry must clear its own deletion error")
        let finalLedger = try StorageQuotaLedger.live(dataRoot: f.root)
        let finalUsage = await finalLedger.usage(), finalPeer = await finalLedger.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(f.model.quotaUsage, finalUsage); expectNoDifference(finalPeer, peerCharge)
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        #expect(finalUsage.reservationCount == 0)
        if bound {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            #expect(await contexts.isProjectionRetired(conversationID: f.original.id))
        }
    }

    @Test(arguments: [false, true])
    func failedBoundProjectionStillRetiresOnRetry(retainPeer: Bool) async throws {
        let f = try await recoveryFixture(bound: true, retainPeer: retainPeer)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let projectionURL = f.root.appending(path: "agent-conversations.json")
        #expect(!FileManager.default.fileExists(atPath: projectionURL.path))
        try FileManager.default.createDirectory(at: projectionURL, withIntermediateDirectories: false)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.errorMessage != nil })
        let original = try await f.store.conversation(id: f.original.id)
        expectNoDifference(original, f.original)
        #expect(!f.model.conversations.contains { $0.id == f.original.id })
        let remainingIDs = f.model.conversations.map(\.id)
        try FileManager.default.removeItem(at: projectionURL)

        f.model.deleteConversation(id: f.original.id)
        #expect(try await eventually { try await f.store.conversation(id: f.original.id) == nil })
        let contexts = try AgentConversationStore(url: projectionURL)
        #expect(await contexts.isProjectionRetired(conversationID: f.original.id),
            "Retry must preserve the original bound projection retirement even after the UI removed the chat")
        #expect(try await eventually { f.model.errorMessage == nil })
        expectNoDifference(f.model.conversations.map(\.id), remainingIDs)
        if retainPeer {
            let peer = try await f.store.conversation(id: f.peer.id)
            expectNoDifference(peer, f.peer)
        }
    }

    private func sql(_ statement: String, databaseURL: URL) throws {
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK)
    }

    @Test(arguments: ["conversation", "attachments"], [false, true])
    func failedStorageDeletionKeepsItsRecoveryUntilRetry(stage: String, bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var original = f.original
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        var metadata: AttachmentMetadata?
        if stage == "attachments" {
            let upload = try await lifecycle.stage(data: Data("Retained attachment bytes".utf8), filename: "retained.txt", declaredMIMEType: "text/plain")
            metadata = try await lifecycle.commit(upload, to: .init(conversationID: original.id, messageID: original.messages[0].id))
            original.messages[0].attachments = [try #require(metadata)]
            try await f.store.upsert(original, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
            f.model.conversations = [original, f.peer]
            await f.model.reconcileQuota()
        }
        let databaseURL = f.root.appending(path: stage == "conversation" ? "conversations.sqlite3" : "attachment-index.sqlite")
        let table = stage == "conversation" ? "conversations" : "attachment_references"
        let identity = stage == "conversation" ? "id" : "conversation_id"
        try sql("CREATE TRIGGER reject_deletion_retry BEFORE DELETE ON \(table) WHEN OLD.\(identity)='\(original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated deletion retry failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.contains { $0.id == original.id } })
        let failure = try #require(f.model.conversationDeletionFailures.first { $0.id == original.id })
        #expect(failure.title == original.title && !failure.isRetrying)
        let saved = try await f.store.conversation(id: original.id)
        expectNoDifference(saved, stage == "conversation" ? original : nil)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
        let failedUsage = await ledger.usage(), retained = await ledger.record(scope: "conversation", key: original.id.uuidString)
        expectNoDifference(f.model.quotaUsage, failedUsage)
        #expect((retained != nil) == (stage == "conversation"))
        if let metadata {
            let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
            #expect(try await index.referenceCount(blobID: metadata.id) == 1)
        }
        f.model.errorMessage = nil // Dismissing the alert must retain the retry row.
        #expect(f.model.conversationDeletionFailures.contains { $0.id == original.id })
        try sql("DROP TRIGGER reject_deletion_retry", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: original.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: original.id) == nil)
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        let replica = try await f.store.subscribeTranscript(conversationID: f.peer.id)
        expectNoDifference(replica.snapshot.messages, f.peer.messages)
        let final = try StorageQuotaLedger.live(dataRoot: f.root)
        let finalUsage = await final.usage(), gone = await final.record(scope: "conversation", key: original.id.uuidString)
        expectNoDifference(f.model.quotaUsage, finalUsage); expectNoDifference(gone, nil)
        #expect(finalUsage.reservationCount == 0 && f.model.errorMessage == nil)
        if let metadata {
            let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
            #expect(try await index.referenceCount(blobID: metadata.id) == 0)
            #expect(try await index.blob(id: metadata.id)?.state == .quarantined)
            let files = AttachmentStore(rootURL: f.root.appending(path: "attachments", directoryHint: .isDirectory))
            #expect(try await files.containsQuarantined(id: metadata.id))
            #expect(try await !files.containsActive(id: metadata.id))
        }
    }

    @Test(arguments: [false, true])
    func duplicateRetryUsesOneAttemptAndPreservesOtherErrors(unrelatedError: Bool) async throws {
        let fault = DeletionRecoveryQuotaFault(), f = try await recoveryFixture(bound: true, fault: fault)
        defer { fault.open(); try? FileManager.default.removeItem(at: f.root) }
        fault.arm(.afterTemporaryWriteBeforeRename)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let first = try #require(f.model.conversationDeletionFailures.first)
        #expect(first.id == f.original.id && first.title == f.original.title && !first.isRetrying)
        let previousError = try #require(f.model.errorMessage)
        fault.hold(.afterTemporaryWriteBeforeRename)
        f.model.retryConversationDeletion(id: f.original.id)
        #expect(f.model.conversationDeletionFailures.first?.isRetrying == true)
        try #require(try await eventually { fault.isWaiting })
        f.model.retryConversationDeletion(id: f.original.id)
        f.model.deleteConversation(id: f.original.id)
        f.model.retryConversationDeletion(id: UUID())
        #expect(f.model.conversationDeletionFailures.count == 1)
        #expect(fault.count == 2)
        if unrelatedError { f.model.errorMessage = previousError }
        fault.open()
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(!fault.timedOut)
        #expect(f.model.errorMessage == (unrelatedError ? previousError : nil))
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root), usage = await ledger.usage()
        expectNoDifference(f.model.quotaUsage, usage)
        #expect(usage.reservationCount == 0)
    }

    @Test func twoFailedDeletionsRetryTheirOwnTargetsIndependently() async throws {
        let f = try await recoveryFixture(bound: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_both_deletions BEFORE DELETE ON conversations BEGIN SELECT RAISE(ABORT,'isolated deletion failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: f.original.id)
        f.model.deleteConversation(id: f.peer.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 2 })
        let replacementID = try #require(f.model.conversations.first?.id)
        #expect(replacementID != f.original.id && replacementID != f.peer.id)
        try sql("DROP TRIGGER reject_both_deletions", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { !f.model.conversationDeletionFailures.contains { $0.id == f.original.id } })
        #expect(f.model.conversationDeletionFailures.map(\.id) == [f.peer.id])
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        f.model.retryConversationDeletion(id: f.peer.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        #expect(try await f.store.conversation(id: f.peer.id) == nil)
        #expect(f.model.conversations.map(\.id) == [replacementID])
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root), usage = await ledger.usage()
        expectNoDifference(f.model.quotaUsage, usage)
        #expect(usage.reservationCount == 0 && f.model.errorMessage == nil)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"],
          [(224.0, false), (224.0, true), (260.0, false), (260.0, true)])
    func actualSidebarKeepsRetryVisibleInEveryLanguage(language: String, appearance: (Double, Bool)) async throws {
        let fault = DeletionRecoveryQuotaFault(), f = try await recoveryFixture(bound: true, fault: fault)
        defer { fault.open(); try? FileManager.default.removeItem(at: f.root) }
        f.model.conversations[0].title = "DELETION RETRY TARGET — Original conversation with a long title to preserve"
        fault.arm(.afterTemporaryWriteBeforeRename)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        f.model.errorMessage = nil
        let (width, dark) = appearance
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for retrying in [false, true] {
            if retrying {
                fault.hold(.afterTemporaryWriteBeforeRename)
                f.model.retryConversationDeletion(id: f.original.id)
                try #require(try await eventually { fault.isWaiting })
            }
            #expect(f.model.conversationDeletionFailures.first?.isRetrying == retrying)
            try await withUIRenderTurn(language: language) {
                let view = FiliconSidebar(onNewGroup: {})
                    .environmentObject(f.model).environment(\.locale, Locale(identifier: language))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .frame(width: width, height: 720)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = NSRect(x: 0, y: 0, width: width, height: 720)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                #expect(!png.isEmpty)
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = false
                request.recognitionLanguages = ["en-US"]
                try VNImageRequestHandler(data: png).perform([request])
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined()
                    .uppercased().filter(\.isLetter)
                #expect(text.contains("DELETIONRETRYTARGET"), "The actual sidebar must keep the failed target visible after dismissing the error")
                if let output {
                    try png.write(to: output.appending(path: "deletion-retry-\(language)-\(Int(width))-\(dark ? "dark" : "light")-\(retrying ? "retrying" : "ready").png"))
                }
            }
        }
        fault.open()
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(!fault.timedOut && f.model.errorMessage == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func nativeDeletionReclaimsOnlyItsOwnRecord(bound: Bool, retainPeer: Bool) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-deletion-tests/\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Delete this history", messages: [
            .init(role: .user, text: "Accepted human input", createdAt: date),
            .init(role: .assistant, text: "Completed reply", createdAt: date.addingTimeInterval(1),
                transcriptCards: [.init(lifecycle: .approved, createdAt: date, updatedAt: date,
                    payload: .autoReview(.init(reviewID: "completed-review", title: "Accepted decision")))])
        ], updatedAt: date.addingTimeInterval(1))
        if bound { original.agentBinding = .init(accountID: "local", agentID: UUID()) }
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Keep this history", messages: [
            .init(role: .user, text: "Unrelated human input", createdAt: date),
            .init(role: .assistant, text: "Unrelated completed reply", createdAt: date.addingTimeInterval(1))
        ], updatedAt: date.addingTimeInterval(1))
        let values = [original] + (retainPeer ? [peer] : [])
        try await store.save(values, activityAt: date)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.registry.register(FakeProvider())
        model.conversations = values
        await model.reconcileQuota()
        let before = try snapshot(root)
        let originalRecord = try #require(before.records.values.first { $0.scope == "conversation" && $0.key == original.id.uuidString })
        let peerRecord = before.records.values.first { $0.scope == "conversation" && $0.key == peer.id.uuidString }
        #expect(originalRecord.byteCount > 0)

        model.deleteConversation(id: original.id)
        #expect(!model.conversations.contains { $0.id == original.id })
        #expect(try await eventually { try await store.conversation(id: original.id) == nil })
        let reclaimed = try await eventually {
            let ledger = try snapshot(root)
            let expected = Set(retainPeer ? [peer.id.uuidString] : [])
            let rows = ledger.records.values.filter { $0.scope == "conversation" }
            return Set(rows.map(\.key)) == expected && ledger.reservations.isEmpty
                && rows.allSatisfy { $0.key != original.id.uuidString }
        }
        #expect(reclaimed, "Deleting the SQL conversation must also reclaim its quota record")
        let after = try snapshot(root)
        expectNoDifference(after.records.values.first { $0.scope == "conversation" && $0.key == original.id.uuidString }, nil)
        expectNoDifference(after.reservations.count, 0)
        if retainPeer {
            let savedPeer = try await store.conversation(id: peer.id)
            expectNoDifference(savedPeer, peer)
            expectNoDifference(after.records.values.first { $0.scope == "conversation" && $0.key == peer.id.uuidString }, peerRecord)
        }
        let reclaimedLedger = try StorageQuotaLedger.live(dataRoot: root)
        let reclaimedUsage = await reclaimedLedger.usage()
        #expect(try await eventually {
            model.quotaUsage?.committedBytes == reclaimedUsage.committedBytes
                && model.quotaUsage?.recordCount == reclaimedUsage.recordCount
                && model.quotaUsage?.reservationCount == 0
        })
        if !retainPeer {
            let replacement = try #require(model.conversations.first)
            #expect(replacement.id != original.id)
            #expect(replacement.messages.isEmpty)
            model.renameConversation(id: replacement.id, title: "Fresh replacement history")
            #expect(try await eventually {
                let ledger = try snapshot(root)
                return try await store.conversation(id: replacement.id)?.title == "Fresh replacement history"
                    && ledger.records.values.contains { $0.scope == "conversation" && $0.key == replacement.id.uuidString && $0.generation == 1 }
                    && ledger.reservations.isEmpty
            })
        }
        let reopened = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        #expect(try await reopened.conversation(id: original.id) == nil)
        await #expect(throws: TranscriptHubError.conversationDeleted(original.id)) {
            try await reopened.subscribeTranscript(conversationID: original.id)
        }
        if bound {
            let contexts = try AgentConversationStore(url: root.appending(path: "agent-conversations.json"))
            #expect(await contexts.isProjectionRetired(conversationID: original.id))
        }
        let reopenedLedger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await reopenedLedger.usage()
        #expect(try await eventually {
            model.quotaUsage?.committedBytes == usage.committedBytes
                && model.quotaUsage?.recordCount == usage.recordCount
                && model.quotaUsage?.reservationCount == 0
        })
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterReservationPersist, .afterCommitPersist])
    func queuedNativeRenameCannotReviveDeletedHistory(point: StorageQuotaFaultPoint) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-quota-deletion-race-tests/\(UUID())", directoryHint: .isDirectory)
        let gate = DeletionQuotaBarrier(root: root)
        defer { gate.open(); try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original history", messages: [
            .init(role: .user, text: "Accepted original input", createdAt: date),
            .init(role: .assistant, text: "Completed original result", createdAt: date,
                transcriptCards: [.init(lifecycle: .approved, createdAt: date, updatedAt: date,
                    payload: .autoReview(.init(reviewID: "original-review", title: "Approved original decision")))])
        ], updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Unrelated history", messages: [
            .init(role: .user, text: "Unrelated accepted input", createdAt: date)
        ], updatedAt: date)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer], activityAt: date)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try gate.inject($0) })
        model.conversations = [original, peer]
        await model.reconcileQuota()
        let initial = try snapshot(root)
        let peerRecord = try #require(initial.records.values.first { $0.scope == "conversation" && $0.key == peer.id.uuidString })
        gate.arm(original.id, point: point)
        model.renameConversation(id: original.id, title: "First pending rename")
        try #require(try await eventually { gate.isWaiting })
        model.renameConversation(id: original.id, title: "Second queued rename")
        try await Task.sleep(for: .milliseconds(100))
        model.deleteConversation(id: original.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await store.conversation(id: original.id) != nil,
            "Deletion must wait for the active quota write before changing SQL")
        gate.open()
        let deleted = try await eventually {
            let ledger = try snapshot(root)
            return try await store.conversation(id: original.id) == nil
                && !ledger.records.values.contains { $0.scope == "conversation" && $0.key == original.id.uuidString }
                && ledger.reservations.isEmpty
        }
        #expect(deleted, "Neither an active nor a queued rename may restore the deleted history or charge")
        #expect(!gate.timedOut)
        #expect(!model.conversations.contains { $0.id == original.id })
        let reopened = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let deletedChat = try await reopened.conversation(id: original.id), savedPeer = try await reopened.conversation(id: peer.id)
        expectNoDifference(deletedChat, nil); expectNoDifference(savedPeer, peer)
        let final = try snapshot(root)
        expectNoDifference(final.records.values.first { $0.scope == "conversation" && $0.key == peer.id.uuidString }, peerRecord)
        expectNoDifference(final.reservations.count, 0)
        #expect(model.errorMessage == nil)
    }
}
