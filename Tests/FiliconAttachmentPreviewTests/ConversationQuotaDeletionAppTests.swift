import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconProviderKit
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
