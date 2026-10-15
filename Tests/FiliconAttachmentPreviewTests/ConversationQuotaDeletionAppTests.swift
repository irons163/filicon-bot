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
    private var reconciliations = 0
    private var waiting = false
    private var expired = false
    var count: Int { lock.withLock { hits } }
    var reconcileCount: Int { lock.withLock { reconciliations } }
    var isWaiting: Bool { lock.withLock { waiting } }
    var timedOut: Bool { lock.withLock { expired } }
    func arm(_ point: StorageQuotaFaultPoint) { lock.withLock { armed = (point, .fail) } }
    func hold(_ point: StorageQuotaFaultPoint) { lock.withLock { armed = (point, .hold) } }
    func open() { release.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let action: Action? = lock.withLock {
            if point == .afterReconcilePersist { reconciliations += 1 }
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

private final class RestartAttachmentFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: AttachmentLifecycleFaultPoint?
    private var hits = 0
    var count: Int { lock.withLock { hits } }
    func arm(_ point: AttachmentLifecycleFaultPoint) { lock.withLock { armed = point } }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        let fail = lock.withLock {
            guard armed == point else { return false }
            armed = nil; hits += 1; return true
        }
        if fail { throw CocoaError(.fileWriteUnknown) }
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
                                 fault: DeletionRecoveryQuotaFault = .init(),
                                 attachmentFaultInjector: @escaping AttachmentLifecycle.FaultInjector = { _ in }) async throws -> RecoveryFixture {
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
            quotaFaultInjector: { try fault.inject($0) }, attachmentFaultInjector: attachmentFaultInjector)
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
        // Retry clears the error before its asynchronous work starts. Wait for
        // terminal publication, which follows the actual quota usage update.
        try #require(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(f.model.errorMessage == nil, "A successful retry must clear its own deletion error")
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

    @Test(arguments: [false, true], [("quota", false), ("quota", true), ("root", false), ("root", true)])
    func repairedQuotaLetsTheExistingModelFinishItsOriginalDeletion(bound: Bool, scenario: (String, Bool)) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let files = AttachmentStore(rootURL: f.root.appending(path: "attachments", directoryHint: .isDirectory))
        let bytes = Data("Retained in-place recovery attachment".utf8)
        var original = f.original, peer = f.peer
        let staged = try await lifecycle.stage(data: bytes, filename: "inplace.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(staged, to: .init(conversationID: original.id, messageID: original.messages[0].id))
        original.messages[0].attachments = [metadata]
        if scenario.1 {
            let shared = try await lifecycle.stage(data: bytes, filename: "peer.txt", declaredMIMEType: "text/plain")
            peer.messages[0].attachments = [try await lifecycle.commit(shared, to: .init(conversationID: peer.id, messageID: peer.messages[0].id))]
        }
        try await f.store.save([original, peer])
        await f.model.reconcileQuota()
        let before = try snapshot(f.root), peerCharge = before.records.values.first { $0.key == peer.id.uuidString }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try Data("retain original deletion recovery authority".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        model.conversations = [original, peer]
        model.deleteConversation(id: f.original.id)
        try #require(try await eventually { model.conversationDeletionFailures.count == 1 })
        try authority.write(to: ledgerURL)
        if scenario.0 == "quota" { await model.reconcileQuota() }
        else {
            await model.reloadRootWorkspace()
            // The queued reload may still be reconnecting and writing state.
            try #require(try await eventually { model.rootConnection.phase == .connected })
        }
        #expect(model.quotaUsage != nil)
        #expect(model.conversationDeletionFailures.map(\.id) == [f.original.id])
        #expect(!model.conversations.contains { $0.id == f.original.id })
        model.retryConversationDeletion(id: f.original.id)
        try #require(try await eventually { model.conversationDeletionFailures.first?.isRetrying != true })
        let target = try await f.store.conversation(id: original.id), savedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(target, nil); expectNoDifference(savedPeer, peer)
        #expect(try await f.store.pendingDeletions().isEmpty)
        #expect(model.conversationDeletionFailures.isEmpty)
        let final = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(await final.record(scope: "conversation", key: f.original.id.uuidString) == nil)
        #expect(await final.record(scope: "conversation", key: f.peer.id.uuidString) != nil)
        let finalPeerCharge = await final.record(scope: "conversation", key: peer.id.uuidString)
        expectNoDifference(finalPeerCharge, peerCharge)
        #expect(await final.usage().reservationCount == 0)
        let inventory = try await files.inventory()
        if scenario.1 {
            #expect(try await files.data(for: peer.messages[0].attachments[0]) == bytes)
            #expect(inventory.active[metadata.id] == Int64(bytes.count))
        } else {
            #expect(inventory.active[metadata.id] == nil && inventory.quarantined[metadata.id] == Int64(bytes.count))
            #expect(try Data(contentsOf: f.root.appending(path: "attachments/quarantine/\(metadata.id.prefix(2))/\(metadata.id)")) == bytes)
        }
        if bound {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            #expect(await contexts.isProjectionRetired(conversationID: f.original.id))
        }
    }

    @Test(arguments: [false, true])
    func inPlaceQuotaRecoveryIsSingleFlightAndFencesLateDeletion(bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound), fault = DeletionRecoveryQuotaFault()
        defer { fault.open(); try? FileManager.default.removeItem(at: f.root) }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        let initial = try snapshot(f.root), charge = initial.records.values.first { $0.key == f.original.id.uuidString }
        let peerCharge = initial.records.values.first { $0.key == f.peer.id.uuidString }
        try Data("Retain unavailable single-flight authority".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        model.conversations = [f.original, f.peer]
        await model.reconcileQuota()
        try authority.write(to: ledgerURL)
        fault.hold(.afterReconcilePersist)
        let first = Task { await model.reconcileQuota() }
        try #require(try await eventually { fault.isWaiting })
        let cancelled = Task { await model.reconcileQuota() }, joined = Task { await model.reconcileQuota() }
        await model.reloadRootWorkspace()
        try await Task.sleep(for: .milliseconds(50))
        cancelled.cancel()
        #expect(model.quotaUsage == nil && fault.reconcileCount == 1)
        let denied = await model.createAgent(name: "Reject while candidate awaits", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(denied == nil && !FileManager.default.fileExists(atPath: f.root.appending(path: "agents.json").path))
        let unchanged = try await f.store.conversation(id: f.original.id)
        expectNoDifference(unchanged, f.original)
        model.deleteConversation(id: f.original.id)
        try #require(try await eventually { model.conversationDeletionFailures.count == 1 })
        let deletionError = try #require(model.errorMessage)
        #expect(try await f.store.pendingDeletions().map(\.id) == [f.original.id])
        fault.open()
        await first.value; await cancelled.value; await joined.value
        try #require(try await eventually { model.rootConnection.phase == .connected })
        #expect(!fault.timedOut && fault.reconcileCount == 1 && model.quotaUsage != nil)
        #expect(model.errorMessage == deletionError && model.startupBanner == nil)
        #expect(!model.conversations.contains { $0.id == f.original.id })
        // A later scan must retain this late retirement even if SQL deletion
        // has already happened and its quota/journal completion is pending.
        try await f.store.delete(id: f.original.id)
        await model.reconcileQuota()
        expectNoDifference(try snapshot(f.root).records.values.first { $0.key == f.original.id.uuidString }, charge)
        model.retryConversationDeletion(id: f.original.id)
        try #require(try await eventually { model.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.pendingDeletions().isEmpty)
        let final = try snapshot(f.root), savedPeer = try await f.store.conversation(id: f.peer.id)
        #expect(!final.records.values.contains { $0.key == f.original.id.uuidString } && final.reservations.isEmpty)
        expectNoDifference(final.records.values.first { $0.key == f.peer.id.uuidString }, peerCharge)
        expectNoDifference(savedPeer, f.peer)
        #expect(model.errorMessage == nil)
        if bound {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            #expect(await contexts.isProjectionRetired(conversationID: f.original.id))
        }
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReconcilePersist], ["quota", "root"])
    func failedInPlaceQuotaRecoveryRemainsClosedAndCanRetry(point: StorageQuotaFaultPoint, entry: String) async throws {
        let f = try await recoveryFixture(bound: false), fault = DeletionRecoveryQuotaFault()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try Data("Retain original failed recovery authority".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        model.conversations = [f.original, f.peer]
        await model.reconcileQuota()
        try authority.write(to: ledgerURL)
        fault.arm(point)
        if entry == "quota" { await model.reconcileQuota() }
        else {
            await model.reloadRootWorkspace()
            try #require(try await eventually { model.rootConnection.phase == .unreachable })
        }
        #expect(fault.count == 1 && model.quotaUsage == nil && model.startupBanner != nil)
        if point == .afterTemporaryWriteBeforeRename { #expect(try Data(contentsOf: ledgerURL) == authority) }
        let denied = await model.createAgent(name: "Reject failed recovery", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(denied == nil && !FileManager.default.fileExists(atPath: f.root.appending(path: "agents.json").path))
        let original = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(original, f.original); expectNoDifference(peer, f.peer)
        await model.reconcileQuota()
        #expect(model.quotaUsage != nil && model.startupBanner == nil && fault.count == 1)
        let created = await model.createAgent(name: "Recovered after transient failure", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(created != nil)
        #expect(try snapshot(f.root).reservations.isEmpty)
    }

    @Test(arguments: ["same-error", "different-error", "search-banner", "dismiss-banner"], [false, true])
    func inPlaceQuotaRecoveryOnlyClearsItsOwnNotices(kind: String, duringRecovery: Bool) async throws {
        let f = try await recoveryFixture(bound: false), fault = DeletionRecoveryQuotaFault()
        defer { fault.open(); try? FileManager.default.removeItem(at: f.root) }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try Data("Retain quota notice ownership".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false,
            quotaFaultInjector: { try fault.inject($0) })
        await model.reconcileQuota()
        let quotaError = try #require(model.errorMessage)
        var retainedError: String?, retainedBanner: String?
        func replaceNotice() async throws {
            switch kind {
            case "same-error": model.errorMessage = quotaError; retainedError = quotaError
            case "different-error": model.errorMessage = "Retain unrelated native operation failure"; retainedError = model.errorMessage
            case "search-banner":
                await model.rebuildConversationSearchIndex()
                retainedBanner = try #require(model.startupBanner)
            default: model.dismissStartupBanner()
            }
        }
        try authority.write(to: ledgerURL)
        if !duringRecovery { try await replaceNotice() }
        fault.hold(.afterReconcilePersist)
        let recovery = Task { await model.reconcileQuota() }
        try #require(try await eventually { fault.isWaiting })
        if duringRecovery { try await replaceNotice() }
        fault.open(); await recovery.value
        #expect(!fault.timedOut && model.quotaUsage != nil)
        #expect(model.errorMessage == retainedError && model.startupBanner == retainedBanner)
    }

    @Test func failedInPlaceInventoryCannotPublishAWriterAndRetainsLimitsAfterRepair() async throws {
        let f = try await recoveryFixture(bound: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try Data("Retain inventory failure authority".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        var oversized = f.original
        oversized.messages[0].text = String(repeating: "X", count: 9 * 1_024 * 1_024)
        try await f.store.save([oversized, f.peer])
        try authority.write(to: ledgerURL)
        await model.reconcileQuota()
        #expect(model.quotaUsage == nil && model.errorMessage != nil && model.startupBanner != nil)
        #expect(try Data(contentsOf: ledgerURL) == authority)
        let denied = await model.createAgent(name: "Reject incomplete inventory", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(denied == nil && !FileManager.default.fileExists(atPath: f.root.appending(path: "agents.json").path))
        try await f.store.save([f.original, f.peer])
        await model.reconcileQuota()
        #expect(model.quotaUsage != nil && model.startupBanner == nil)
        let created = await model.createAgent(name: "Healthy in-place limit", summary: "", instructions: "", providerID: "fixture", modelID: "test")
        #expect(created != nil)
        let agentsURL = f.root.appending(path: "agents.json"), agents = try Data(contentsOf: agentsURL), quota = try Data(contentsOf: ledgerURL)
        let oversizedAgent = await model.createAgent(name: "Keep restored record limit", summary: "", instructions: String(repeating: "X", count: 9 * 1_024 * 1_024), providerID: "fixture", modelID: "test")
        #expect(oversizedAgent == nil)
        #expect(try Data(contentsOf: agentsURL) == agents && Data(contentsOf: ledgerURL) == quota)
        let original = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(original, f.original); expectNoDifference(peer, f.peer)
        #expect(try snapshot(f.root).reservations.isEmpty)
    }

    @Test(arguments: [false, true], ["invalid-json", "ledger-directory"])
    func unavailableQuotaKeepsDurableDeletionWithoutDeletingHistory(bound: Bool, damage: String) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json")
        try FileManager.default.removeItem(at: ledgerURL)
        let poison = Data("retain failed deletion quota authority".utf8)
        let evidence: URL
        if damage == "invalid-json" { evidence = ledgerURL }
        else {
            try FileManager.default.createDirectory(at: ledgerURL, withIntermediateDirectories: false)
            evidence = ledgerURL.appending(path: "original-evidence")
        }
        try poison.write(to: evidence)
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        model.conversations = [f.original, f.peer]
        model.deleteConversation(id: f.original.id)
        try #require(try await eventually {
            if !model.conversationDeletionFailures.isEmpty { return true }
            return try await f.store.conversation(id: f.original.id) == nil
        })
        // Let the admitted attempt finish before inspecting its durable result.
        for _ in 0..<100 where model.conversationDeletionFailures.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let target = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(target, f.original); expectNoDifference(peer, f.peer)
        let pending = try await f.store.pendingDeletions()
        expectNoDifference(pending, [.init(id: f.original.id, title: f.original.title, binding: f.original.agentBinding)])
        #expect(model.conversationDeletionFailures.map(\.id) == [f.original.id])
        #expect(!model.conversations.contains { $0.id == f.original.id })
        #expect(try Data(contentsOf: evidence) == poison)
        if bound {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            #expect(!(await contexts.isProjectionRetired(conversationID: f.original.id)))
        }
    }

    @Test(arguments: [false, true], [("invalid-json", false), ("invalid-json", true), ("ledger-directory", false), ("ledger-directory", true)])
    func repairedQuotaResumesDeletionWithoutLosingPeerBytes(bound: Bool, scenario: (String, Bool)) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let files = AttachmentStore(rootURL: f.root.appending(path: "attachments", directoryHint: .isDirectory))
        let bytes = Data("retained quota repair attachment bytes".utf8)
        var original = f.original, peer = f.peer
        let upload = try await lifecycle.stage(data: bytes, filename: "quota-target.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(upload, to: .init(conversationID: original.id, messageID: original.messages[0].id))
        original.messages[0].attachments = [metadata]
        if scenario.1 {
            let shared = try await lifecycle.stage(data: bytes, filename: "quota-peer.txt", declaredMIMEType: "text/plain")
            peer.messages[0].attachments = [try await lifecycle.commit(shared, to: .init(conversationID: peer.id, messageID: peer.messages[0].id))]
        }
        try await f.store.save([original, peer])
        await f.model.reconcileQuota()
        let ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        let previous = try StorageQuotaLedger.live(dataRoot: f.root), peerCharge = await previous.record(scope: "conversation", key: peer.id.uuidString)
        try FileManager.default.removeItem(at: ledgerURL)
        if scenario.0 == "invalid-json" { try Data("invalid deletion repair authority".utf8).write(to: ledgerURL) }
        else { try FileManager.default.createDirectory(at: ledgerURL, withIntermediateDirectories: false) }
        let unavailable = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        unavailable.conversations = [original, peer]
        unavailable.deleteConversation(id: original.id)
        try #require(try await eventually { unavailable.conversationDeletionFailures.count == 1 })
        #expect(try await files.data(for: metadata) == bytes)
        try FileManager.default.removeItem(at: ledgerURL); try authority.write(to: ledgerURL)
        unavailable.retryConversationDeletion(id: original.id)
        try #require(try await eventually { unavailable.conversationDeletionFailures.first?.isRetrying == false })
        let refused = try await f.store.conversation(id: original.id)
        expectNoDifference(refused, original)
        #expect(try Data(contentsOf: ledgerURL) == authority)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        #expect(reopened.conversationDeletionFailures.map(\.id) == [original.id])
        #expect(!reopened.conversations.contains { $0.id == original.id })
        reopened.retryConversationDeletion(id: original.id)
        try #require(try await eventually { reopened.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: original.id) == nil)
        #expect(try await f.store.pendingDeletions().isEmpty)
        let storedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(storedPeer, peer)
        let final = try StorageQuotaLedger.live(dataRoot: f.root), finalPeer = await final.record(scope: "conversation", key: peer.id.uuidString)
        expectNoDifference(finalPeer, peerCharge)
        #expect(await final.record(scope: "conversation", key: original.id.uuidString) == nil)
        #expect(await final.usage().reservationCount == 0)
        let inventory = try await files.inventory()
        if scenario.1 {
            #expect(try await files.data(for: peer.messages[0].attachments[0]) == bytes)
            #expect(inventory.active[metadata.id] == Int64(bytes.count))
        } else {
            #expect(inventory.active[metadata.id] == nil && inventory.quarantined[metadata.id] == Int64(bytes.count))
            #expect(try Data(contentsOf: f.root.appending(path: "attachments/quarantine/\(metadata.id.prefix(2))/\(metadata.id)")) == bytes)
        }
    }

    @Test(arguments: [(AttachmentLifecycleFaultPoint.afterRemoveReferenceDatabase, false), (.afterRemoveReferenceDatabase, true), (.afterQuarantineFileMove, false)])
    func reopenedDeletionFinishesIndexedFileTransitionsAndKeepsPeerBytes(scenario: (AttachmentLifecycleFaultPoint, Bool)) async throws {
        let fault = RestartAttachmentFault()
        let f = try await recoveryFixture(bound: true, attachmentFaultInjector: { try fault.inject($0) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let files = AttachmentStore(rootURL: f.root.appending(path: "attachments", directoryHint: .isDirectory))
        let bytes = Data("owned deletion recovery bytes".utf8), legacyBytes = Data("retain legacy peer bytes".utf8)
        var original = f.original, peer = f.peer
        let upload = try await lifecycle.stage(data: bytes, filename: "owned.txt", declaredMIMEType: "text/plain")
        let owned = try await lifecycle.commit(upload, to: .init(conversationID: original.id, messageID: original.messages[0].id))
        original.messages[0].attachments = [owned]
        var shared: AttachmentMetadata?
        if scenario.1 {
            let peerUpload = try await lifecycle.stage(data: bytes, filename: "shared-peer.txt", declaredMIMEType: "text/plain")
            shared = try await lifecycle.commit(peerUpload, to: .init(conversationID: peer.id, messageID: peer.messages[0].id))
            peer.messages[0].attachments.append(try #require(shared))
        }
        let legacy = try await files.ingest(data: legacyBytes, filename: "legacy-peer.txt", declaredMIMEType: "text/plain")
        peer.messages[0].attachments.append(legacy)
        try await f.store.save([original, peer])
        f.model.conversations = [original, peer]
        await f.model.reconcileQuota()
        fault.arm(scenario.0)
        f.model.deleteConversation(id: original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        #expect(fault.count == 1)
        #expect(try await f.store.pendingDeletions().map(\.id) == [original.id])
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        reopened.retryConversationDeletion(id: original.id)
        #expect(try await eventually { reopened.conversationDeletionFailures.isEmpty })
        let references = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let state = try await references.blob(id: owned.id)?.state, inventory = try await files.inventory()
        if let shared {
            #expect(state == .active)
            #expect(try await references.referenceCount(blobID: owned.id) == 1)
            #expect(try await files.data(for: shared) == bytes)
        } else {
            #expect(state == .quarantined)
            #expect(inventory.active[owned.id] == nil && inventory.quarantined[owned.id] == Int64(bytes.count))
            let quarantined = f.root.appending(path: "attachments/quarantine/\(owned.id.prefix(2))/\(owned.id)")
            #expect(try Data(contentsOf: quarantined) == bytes)
        }
        #expect(try await files.data(for: legacy) == legacyBytes)
        let storedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(storedPeer, peer)
        #expect(try await f.store.pendingDeletions().isEmpty)
    }

    @Test(arguments: ["conversation", "quota", "attachments"], [false, true])
    func interruptedDeletionReturnsAfterReopeningTheNativeModel(stage: String, bound: Bool) async throws {
        let fault = DeletionRecoveryQuotaFault(), f = try await recoveryFixture(bound: bound, fault: fault)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        let attachmentURL = f.root.appending(path: "attachment-index.sqlite")
        var original = f.original
        if stage == "attachments" {
            let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
            let upload = try await lifecycle.stage(data: Data("restart-recovery-file".utf8), filename: "restart.txt", declaredMIMEType: "text/plain")
            original.messages[0].attachments = [try await lifecycle.commit(upload, to: .init(conversationID: original.id, messageID: original.messages[0].id))]
            try await f.store.upsert(original, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
            f.model.conversations[0] = original
            await f.model.reconcileQuota()
            try sql("CREATE TRIGGER reject_restart_attachment BEFORE DELETE ON attachment_references BEGIN SELECT RAISE(ABORT,'isolated restart attachment failure'); END", databaseURL: attachmentURL)
        } else if stage == "conversation" {
            try sql("CREATE TRIGGER reject_restart_conversation BEFORE DELETE ON conversations WHEN OLD.id='\(original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated restart conversation failure'); END", databaseURL: databaseURL)
        } else { fault.arm(.afterTemporaryWriteBeforeRename) }
        f.model.deleteConversation(id: original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.registry.register(FakeProvider())
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        #expect(reopened.conversationDeletionFailures.map(\.id) == [original.id], "The original deletion must remain retryable after reopening")
        #expect(!reopened.conversations.contains { $0.id == original.id }, "A pending deletion must stay out of the reopened workspace")
        guard let restored = reopened.conversationDeletionFailures.first else { return }
        #expect(restored.title == original.title && !restored.isRetrying)
        if stage == "conversation" { try sql("DROP TRIGGER reject_restart_conversation", databaseURL: databaseURL) }
        if stage == "attachments" { try sql("DROP TRIGGER reject_restart_attachment", databaseURL: attachmentURL) }
        reopened.retryConversationDeletion(id: original.id)
        #expect(try await eventually { reopened.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: original.id) == nil)
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(await ledger.record(scope: "conversation", key: original.id.uuidString) == nil)
        #expect(await ledger.usage().reservationCount == 0)
        if bound {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            #expect(await contexts.isProjectionRetired(conversationID: original.id))
        }
        let second = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await second.reloadRootWorkspace()
        #expect(try await eventually { second.rootConnection.phase == .connected })
        #expect(second.conversationDeletionFailures.isEmpty)
        #expect(!second.conversations.contains { $0.id == original.id })
    }

    @Test(arguments: ["admit", "complete"], [false, true])
    func durableDeletionDatabaseFailuresKeepTheOriginalContext(stage: String, bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let database = f.root.appending(path: "conversations.sqlite3")
        let operation = stage == "admit" ? "INSERT" : "DELETE"
        try sql("CREATE TRIGGER reject_durable_deletion BEFORE \(operation) ON pending_conversation_deletions BEGIN SELECT RAISE(ABORT,'isolated durable deletion failure'); END", databaseURL: database)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let marker = try await f.store.pendingDeletions(), original = try await f.store.conversation(id: f.original.id)
        if stage == "admit" {
            expectNoDifference(marker, []); expectNoDifference(original, f.original)
        } else {
            #expect(marker.map(\.id) == [f.original.id]); expectNoDifference(original, nil)
        }
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        if stage == "admit" {
            #expect(reopened.conversationDeletionFailures.isEmpty)
            #expect(reopened.conversations.contains { $0.id == f.original.id })
        } else {
            #expect(reopened.conversationDeletionFailures.map(\.id) == [f.original.id])
        }
        try sql("DROP TRIGGER reject_durable_deletion", databaseURL: database)
        let retryModel = stage == "admit" ? f.model : reopened
        retryModel.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { retryModel.conversationDeletionFailures.isEmpty })
        let pending = try await f.store.pendingDeletions(), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(pending, []); expectNoDifference(peer, f.peer)
        #expect(try await f.store.conversation(id: f.original.id) == nil)
    }

    @Test(arguments: [false, true])
    func reopenedPendingDeletionRebuildsMissingQuotaWithoutReopeningTheTarget(bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let database = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_missing_quota BEFORE DELETE ON conversations WHEN OLD.id='\(f.original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated missing quota deletion'); END", databaseURL: database)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        try FileManager.default.removeItem(at: f.root.appending(path: "quota/storage-quota-v1.json"))
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        await reopened.reconcileQuota()
        let rebuilt = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(await rebuilt.record(scope: "conversation", key: f.original.id.uuidString) != nil)
        #expect(await rebuilt.record(scope: "conversation", key: f.peer.id.uuidString) != nil)
        #expect(!reopened.conversations.contains { $0.id == f.original.id })
        try sql("DROP TRIGGER reject_missing_quota", databaseURL: database)
        reopened.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { reopened.conversationDeletionFailures.isEmpty })
        await reopened.reconcileQuota()
        let final = try StorageQuotaLedger.live(dataRoot: f.root), peer = try await f.store.conversation(id: f.peer.id)
        #expect(await final.record(scope: "conversation", key: f.original.id.uuidString) == nil)
        #expect(await final.usage().reservationCount == 0)
        expectNoDifference(peer, f.peer)
    }

    @Test(arguments: [false, true], [false, true])
    func pendingDeletionStaysExcludedAfterActualRootReload(hidden: Bool, retainPeer: Bool) async throws {
        let f = try await recoveryFixture(bound: true, retainPeer: retainPeer)
        defer { try? FileManager.default.removeItem(at: f.root) }
        var original = f.original
        if hidden {
            original.hiddenAt = Date(timeIntervalSince1970: 1_000)
            try await f.store.upsert(original, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
            f.model.conversations[0] = original
            await f.model.reconcileQuota()
        }
        f.model.selection = original.id
        f.model.route = .conversation(original.id)
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_reload_deletion BEFORE DELETE ON conversations WHEN OLD.id='\(original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated reload deletion failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let selectedID = try #require(f.model.selection)
        let failure = try #require(f.model.conversationDeletionFailures.first)
        f.model.draft = "DRAFT_MUST_SURVIVE_DELETION_RELOAD"
        f.model.errorMessage = nil
        await f.model.reloadRootWorkspace()
        try #require(try await eventually { f.model.rootConnection.phase == .connected })
        #expect(!f.model.conversations.contains { $0.id == original.id }, "A root reload must not restore a retired chat from its still-durable SQL row")
        #expect(!f.model.visibleConversations.contains { $0.id == original.id })
        #expect(!f.model.hiddenConversations.contains { $0.id == original.id })
        #expect(f.model.selection == selectedID)
        #expect(f.model.selectedConversation?.id == selectedID, "The last-chat replacement must survive a metadata reload before it has been persisted")
        #expect(f.model.draft == "DRAFT_MUST_SURVIVE_DELETION_RELOAD")
        expectNoDifference(f.model.conversationDeletionFailures, [failure])
        let stored = try await f.store.conversation(id: original.id)
        expectNoDifference(stored, original)
        let failedLedger = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(await failedLedger.record(scope: "conversation", key: original.id.uuidString) != nil)

        try sql("DROP TRIGGER reject_reload_deletion", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: original.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: original.id) == nil)
        await f.model.reloadRootWorkspace()
        #expect(f.model.selection == selectedID && f.model.selectedConversation?.id == selectedID)
        #expect(f.model.draft == "DRAFT_MUST_SURVIVE_DELETION_RELOAD")
        if retainPeer {
            let peer = try await f.store.conversation(id: f.peer.id)
            expectNoDifference(peer, f.peer)
        } else {
            f.model.renameConversation(id: selectedID, title: "Replacement saved after root reload")
            #expect(try await eventually { try await f.store.conversation(id: selectedID)?.title == "Replacement saved after root reload" })
            let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
            #expect(await ledger.record(scope: "conversation", key: selectedID.uuidString)?.generation == 1)
            var saved = try #require(try await f.store.conversation(id: selectedID))
            saved.title = saved.title.uppercased()
            try await f.store.upsert(saved, replacingLoadedMessageIDs: [], historyComplete: true)
            await f.model.reloadRootWorkspace()
            #expect(f.model.selectedConversation?.title == saved.title,
                "After native persistence the replacement must accept fresh canonical metadata")
        }
        let final = try StorageQuotaLedger.live(dataRoot: f.root), usage = await final.usage()
        #expect(usage.reservationCount == 0)
        #expect(!f.model.conversations.contains { $0.id == original.id })
        #expect(f.model.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func interruptedProjectionRetirementKeepsItsBindingAcrossReopen(retainPeer: Bool) async throws {
        let f = try await recoveryFixture(bound: true, retainPeer: retainPeer)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let projection = f.root.appending(path: "agent-conversations.json")
        try FileManager.default.createDirectory(at: projection, withIntermediateDirectories: false)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let marker = try #require(try await f.store.pendingDeletions().first)
        #expect(marker.binding == f.original.agentBinding)
        try FileManager.default.removeItem(at: projection)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        #expect(reopened.conversationDeletionFailures.map(\.id) == [f.original.id])
        reopened.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { reopened.conversationDeletionFailures.isEmpty })
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        let contexts = try AgentConversationStore(url: projection)
        #expect(await contexts.isProjectionRetired(conversationID: f.original.id))
        #expect(try await f.store.pendingDeletions().isEmpty)
        if retainPeer {
            let peer = try await f.store.conversation(id: f.peer.id)
            expectNoDifference(peer, f.peer)
        }
    }

    @Test(arguments: ["route", "search"], [false, true])
    func capturedConversationEntryCannotReopenPendingDeletion(entry: String, bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_entry_deletion BEFORE DELETE ON conversations WHEN OLD.id='\(f.original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated entry deletion failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        f.model.errorMessage = nil
        f.model.selectRoute(.search)
        let beforeSelection = f.model.selection, beforeHistory = f.model.navigationHistory.entries
        if entry == "route" { f.model.selectRoute(.conversation(f.original.id)) }
        else { f.model.openSearchResult(f.original) }
        #expect(f.model.route == .search && f.model.selection == beforeSelection)
        expectNoDifference(f.model.navigationHistory.entries, beforeHistory)
        #expect(!f.model.conversations.contains { $0.id == f.original.id })
        #expect(f.model.conversationDeletionFailures.map(\.id) == [f.original.id])
        try sql("DROP TRIGGER reject_entry_deletion", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        let peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        #expect(!f.model.conversations.contains { $0.id == f.original.id })
        #expect(f.model.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func pendingDeletionStaysExcludedWhenLoadingRemainingPages(bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let fillers = (0..<52).map { index in
            Conversation(title: "Untouched paged history \(index)", messages: [
                .init(role: .user, text: "Untouched paged input \(index)", createdAt: Date(timeIntervalSince1970: 2_000 + Double(index)))
            ], updatedAt: Date(timeIntervalSince1970: 2_000 + Double(index)))
        }
        try await f.store.save([f.original, f.peer] + fillers, activityAt: Date(timeIntervalSince1970: 3_000))
        await f.model.reconcileQuota()
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_paged_deletion BEFORE DELETE ON conversations WHEN OLD.id='\(f.original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated paged deletion failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        f.model.errorMessage = nil
        await f.model.reloadRootWorkspace()
        try #require(try await eventually { f.model.rootConnection.phase == .connected })
        #expect(f.model.conversations.count == 50 && f.model.hasMoreConversations)
        await f.model.loadMoreConversations()
        #expect(!f.model.hasMoreConversations)
        #expect(!f.model.conversations.contains { $0.id == f.original.id })
        #expect(f.model.conversations.count == 53)
        #expect(Set(f.model.conversations.map(\.id)) == Set(fillers.map(\.id) + [f.peer.id]))
        #expect(f.model.conversationDeletionFailures.map(\.id) == [f.original.id])
        let before = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(await before.record(scope: "conversation", key: f.original.id.uuidString) != nil)
        try sql("DROP TRIGGER reject_paged_deletion", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        let stored = try await f.store.load()
        expectNoDifference(stored.first { $0.id == f.peer.id }, f.peer)
        for filler in fillers { expectNoDifference(stored.first { $0.id == filler.id }, filler) }
        let final = try StorageQuotaLedger.live(dataRoot: f.root), usage = await final.usage()
        #expect(await final.record(scope: "conversation", key: f.original.id.uuidString) == nil)
        #expect(usage.reservationCount == 0 && f.model.errorMessage == nil)
    }

    @Test(arguments: ["conversations", "messages", "files"], [false, true])
    func pendingDeletionIsRemovedFromCurrentAndRefreshedSearch(mode: String, bound: Bool) async throws {
        let f = try await recoveryFixture(bound: bound)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        try #require(bitmap.bitmapData).initialize(repeating: 128, count: bitmap.bytesPerRow * 8)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        var original = f.original, peer = f.peer
        original.title = "DELETIONSEARCH original"; peer.title = "DELETIONSEARCH peer"
        original.messages[0].text = "DELETIONSEARCH original accepted input"
        peer.messages[0].text = "DELETIONSEARCH peer accepted input"
        let originalUpload = try await lifecycle.stage(data: png, filename: "deletionsearch-original.png", declaredMIMEType: "image/png")
        let originalAttachment = try await lifecycle.commit(originalUpload, to: .init(conversationID: original.id, messageID: original.messages[0].id))
        original.messages[0].attachments = [originalAttachment]
        let peerUpload = try await lifecycle.stage(data: png, filename: "deletionsearch-peer.png", declaredMIMEType: "image/png")
        let peerAttachment = try await lifecycle.commit(peerUpload, to: .init(conversationID: peer.id, messageID: peer.messages[0].id))
        peer.messages[0].attachments = [peerAttachment]
        try await f.store.save([original, peer], activityAt: Date(timeIntervalSince1970: 1_000))
        f.model.conversations = [original, peer]
        await f.model.reconcileQuota()
        if mode == "conversations" { f.model.globalSearchTab = .conversations }
        else if mode == "messages" { f.model.globalSearchTab = .messages }
        else { f.model.globalSearchTab = .files }
        f.model.searchQuery = "DELETIONSEARCH"
        await f.model.performGlobalSearch()
        func ids() -> Set<UUID> {
            if mode == "conversations" { return Set(f.model.searchResults.map(\.id)) }
            if mode == "messages" { return Set(f.model.globalMessageSearchResults.map(\.conversationID)) }
            return Set(f.model.globalMediaSearchResults.map(\.conversationID))
        }
        #expect(ids() == [original.id, peer.id])
        let capturedMessage = GlobalMessageSearchHit(conversationID: original.id, messageID: original.messages[0].id,
            role: .user, timestamp: original.messages[0].createdAt, snippet: original.messages[0].text)
        let capturedFile = GlobalMediaSearchHit(conversationID: original.id, messageID: original.messages[0].id,
            attachmentID: originalAttachment.id, name: originalAttachment.filename, mimeType: originalAttachment.mimeType,
            kind: originalAttachment.kind, timestamp: original.messages[0].createdAt)
        let databaseURL = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_search_deletion BEFORE DELETE ON conversations WHEN OLD.id='\(original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated search deletion failure'); END", databaseURL: databaseURL)
        f.model.deleteConversation(id: original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        #expect(ids() == [peer.id], "Delete must remove the retired ID from results already visible on screen")
        f.model.errorMessage = nil
        await f.model.performGlobalSearch()
        #expect(ids() == [peer.id], "Fresh queries must not publish the still-durable retired SQL row")
        f.model.selectRoute(.search)
        await f.model.openGlobalMessageSearchHit(capturedMessage)
        await f.model.openGlobalMediaSearchHit(capturedFile)
        #expect(f.model.route == .search && f.model.requestedMessageJumpID == nil && f.model.attachmentPreview == nil)
        #expect(!f.model.conversations.contains { $0.id == original.id })
        #expect(f.model.errorMessage == nil)
        try sql("DROP TRIGGER reject_search_deletion", databaseURL: databaseURL)
        f.model.retryConversationDeletion(id: original.id)
        #expect(try await eventually { f.model.conversationDeletionFailures.isEmpty })
        let savedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(savedPeer, peer)
        let reference = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        #expect(try await reference.referenceCount(blobID: peerAttachment.id) == 1)
        #expect(try await reference.blob(id: peerAttachment.id)?.state == .active)
        let files = AttachmentStore(rootURL: f.root.appending(path: "attachments", directoryHint: .isDirectory))
        #expect(try await files.data(for: peerAttachment) == png)
        let peerHit = GlobalMessageSearchHit(conversationID: peer.id, messageID: peer.messages[0].id,
            role: .user, timestamp: peer.messages[0].createdAt, snippet: peer.messages[0].text)
        await f.model.openGlobalMessageSearchHit(peerHit)
        #expect(f.model.route == .conversation(peer.id) && f.model.selection == peer.id)
        #expect(f.model.requestedMessageJumpID == peer.messages[0].id)
        expectNoDifference(f.model.selectedConversation?.messages, peer.messages)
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
    func actualSidebarShowsTheRestoredDeletionAfterReopen(language: String, appearance: (Double, Bool)) async throws {
        let f = try await recoveryFixture(bound: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.model.conversations[0].title = "RESTART RETRY TARGET — Original deletion context"
        let database = f.root.appending(path: "conversations.sqlite3")
        try sql("CREATE TRIGGER reject_sidebar_restart BEFORE DELETE ON conversations WHEN OLD.id='\(f.original.id.uuidString)' BEGIN SELECT RAISE(ABORT,'isolated sidebar restart'); END", databaseURL: database)
        f.model.deleteConversation(id: f.original.id)
        try #require(try await eventually { f.model.conversationDeletionFailures.count == 1 })
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadRootWorkspace()
        try #require(try await eventually { reopened.rootConnection.phase == .connected })
        #expect(reopened.errorMessage == nil && reopened.conversationDeletionFailures.count == 1)
        let (width, dark) = appearance
        try await withUIRenderTurn(language: language) {
            let view = FiliconSidebar(onNewGroup: {}).environmentObject(reopened)
                .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: width, height: 720)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(x: 0, y: 0, width: width, height: 720)
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate; request.usesLanguageCorrection = false; request.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(data: png).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined().uppercased().filter(\.isLetter)
            #expect(text.contains("RESTARTRETRYTARGET"), "The cold workspace must render the original durable retry target")
            if let path = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let output = URL(fileURLWithPath: path, isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try png.write(to: output.appending(path: "deletion-restart-\(language)-\(Int(width))-\(dark ? "dark" : "light").png"))
            }
        }
        try sql("DROP TRIGGER reject_sidebar_restart", databaseURL: database)
        reopened.retryConversationDeletion(id: f.original.id)
        #expect(try await eventually { reopened.conversationDeletionFailures.isEmpty })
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
