import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconAgents
import FiliconDomain
import FiliconPersistence
@testable import Filicon

private actor QuotaWriteGate {
    var entered = false
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private actor QuotaWriteProbe {
    var started = false
    var finished = false
    var operations: [String] = []
    func start() { started = true }
    func finish() { finished = true }
    func record(_ value: String) { operations.append(value) }
}

@Suite("App quota write sequencing", .serialized, .timeLimit(.minutes(1)))
struct AppQuotaWriterTests {
    private struct BoundFixture {
        let root: URL
        let ledger: StorageQuotaLedger
        let writer: AppQuotaWriter
        let store: ConversationStore
        let original: Conversation
        let peer: Conversation
        let binding: DirectConversationAgentBinding
        let runID: UUID
        let acceptedReview: TranscriptCard
        var key: String { original.id.uuidString }
    }

    private func boundFixture() async throws -> BoundFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-queued-binding-\(UUID())")
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let binding = DirectConversationAgentBinding(accountID: "original-account", agentID: UUID())
        let completedReview = TranscriptCard(lifecycle: .approved, createdAt: date, updatedAt: date,
            payload: .autoReview(.init(reviewID: "first-completed-review", title: "First accepted decision")))
        var accepted = TranscriptCard(lifecycle: .running, createdAt: date.addingTimeInterval(20),
            updatedAt: date.addingTimeInterval(20), payload: .autoReview(.init(reviewID: "queued-review", title: "Queued decision")))
        let run = ChatMessage(role: .assistant, text: "", createdAt: date.addingTimeInterval(19), deliveryStatus: .streaming,
            toolActivities: [.init(id: "queued-settings", name: "update_state")])
        var original = Conversation(title: "Original owner", messages: (0..<8).map {
            ChatMessage(role: .user, text: "Earlier accepted history \($0)", createdAt: date.addingTimeInterval(Double($0)))
        } + [
            .init(role: .user, text: "First completed human input", createdAt: date.addingTimeInterval(15)),
            .init(role: .assistant, text: "First completed result", createdAt: date.addingTimeInterval(16)),
            .init(role: .assistant, text: "", createdAt: date.addingTimeInterval(17), transcriptCards: [completedReview]),
            .init(role: .user, text: "Second accepted human input", createdAt: date.addingTimeInterval(18)),
            run,
            .init(role: .assistant, text: "", createdAt: date.addingTimeInterval(20), transcriptCards: [accepted])
        ], updatedAt: date.addingTimeInterval(20))
        original.agentBinding = binding
        DirectMessageAddressing.assignMissing(in: &original)
        var peer = Conversation(title: "Unrelated owner", messages: [
            .init(role: .user, text: "Never replace unrelated history", createdAt: date)
        ], updatedAt: date)
        peer.agentBinding = .init(accountID: binding.accountID, agentID: UUID())
        try await store.save([original, peer], activityAt: date)
        accepted.lifecycle = .approved
        return .init(root: root, ledger: ledger, writer: writer, store: store, original: original, peer: peer,
            binding: binding, runID: run.id, acceptedReview: accepted)
    }

    private func holdOriginalWrite(_ f: BoundFixture, gate: QuotaWriteGate) -> Task<Void, any Error> {
        Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                // Hold a real reservation after its SQL write but before its
                // quota commit, allowing the next call to queue naturally.
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                    historyComplete: true)
                await gate.wait()
            }
        }
    }

    private func completedProposal(_ f: BoundFixture, historyComplete: Bool) -> Conversation {
        var proposed = f.original
        let ri = proposed.messages.firstIndex { $0.id == f.runID }!
        proposed.messages[ri].deliveryStatus = .succeeded
        proposed.messages[ri].toolActivities[0].status = .succeeded
        proposed.messages[ri].toolActivities[0].result = "Original queued write completed"
        let ci = proposed.messages.firstIndex { $0.transcriptCards.contains { $0.id == f.acceptedReview.id } }!
        proposed.messages[ci].transcriptCards = [f.acceptedReview]
        if !historyComplete { proposed.messages = Array(proposed.messages.suffix(3)) }
        proposed.messages.append(.init(role: .assistant, text: "ORIGINAL_QUEUED_REPLY", createdAt: Date(timeIntervalSince1970: 1_100)))
        proposed.updatedAt = Date(timeIntervalSince1970: 1_100)
        return proposed
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test(arguments: [false, true])
    func sameConversationWritesWaitForCommitOrFailure(firstFails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-sequence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        let writer = AppQuotaWriter(ledger: ledger), store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let human = ChatMessage(role: .user, text: "Accepted human input", createdAt: date)
        let review = ChatMessage(role: .assistant, text: "", createdAt: date, transcriptCards: [
            .init(lifecycle: .approved, createdAt: date, updatedAt: date,
                payload: .autoReview(.init(reviewID: "accepted-review", title: "Accepted settings")))
        ])
        let run = ChatMessage(role: .assistant, text: "", createdAt: date, deliveryStatus: .streaming,
            toolActivities: [.init(id: "settings", name: "update_state")])
        let pending = Conversation(title: "Renamed during settings save", messages: [human, review, run], updatedAt: date)
        var complete = pending
        complete.messages[2].deliveryStatus = .succeeded
        complete.messages[2].toolActivities[0].status = .succeeded
        complete.messages[2].toolActivities[0].result = "Saved"
        let final = complete, key = pending.id.uuidString
        let first = Task {
            try await writer.perform(scope: "conversation", key: key, data: JSONEncoder().encode(pending)) {
                await gate.wait()
                if firstFails { throw CocoaError(.fileWriteUnknown) }
                try await store.upsert(pending, replacingLoadedMessageIDs: [], historyComplete: true)
                await probe.record("rename")
            }
        }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let second = Task {
            await probe.start()
            do {
                try await writer.perform(scope: "conversation", key: key, data: JSONEncoder().encode(final)) {
                    try await store.upsert(final, replacingLoadedMessageIDs: Set(pending.messages.map(\.id)), historyComplete: true)
                    await probe.record("finish")
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { second.cancel() }
        try await waitUntil { await probe.started }
        // The first operation is genuinely suspended with a durable quota
        // reservation. A later completion must queue instead of conflicting.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        await gate.open()
        if firstFails { await #expect(throws: CocoaError.self) { try await first.value } }
        else { try await first.value }
        try await second.value
        let saved = try await store.conversation(id: pending.id), operations = await probe.operations
        expectNoDifference(saved, final)
        expectNoDifference(operations, firstFails ? ["finish"] : ["rename", "finish"])
        let record = await ledger.record(scope: "conversation", key: key), usage = await ledger.usage()
        expectNoDifference(record?.generation, firstFails ? 1 : 2)
        expectNoDifference(record?.byteCount, Int64(try JSONEncoder().encode(final).count))
        expectNoDifference(usage.reservationCount, 0)
        let replica = try await store.subscribeTranscript(conversationID: pending.id)
        expectNoDifference(replica.snapshot.messages, final.messages)
    }

    @Test func differentRecordsDoNotWaitForAnUnrelatedWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-independent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger), gate = QuotaWriteGate()
        let first = Task { try await writer.perform(scope: "conversation", key: "first", data: Data([1])) { await gate.wait() } }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        try await writer.perform(scope: "conversation", key: "other", data: Data([2])) {}
        let other = await ledger.record(scope: "conversation", key: "other"), waiting = await ledger.usage()
        expectNoDifference(other?.generation, 1); expectNoDifference(waiting.reservationCount, 1)
        await gate.open(); try await first.value
        let settled = await ledger.usage(); expectNoDifference(settled.reservationCount, 0)
    }

    @Test func cancelledQueuedWriteDoesNotRunOrBlockTheFollowingWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-cancelled-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        let first = Task { try await writer.perform(scope: "conversation", key: "same", data: Data([1])) { await gate.wait() } }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let cancelled = Task {
            await probe.start()
            try await writer.perform(scope: "conversation", key: "same", data: Data([2])) { await probe.record("cancelled") }
        }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100)); cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let next = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data([3])) { await probe.record("next") }
        }
        defer { next.cancel() }
        await gate.open(); try await first.value; try await next.value
        let operations = await probe.operations, record = await ledger.record(scope: "conversation", key: "same")
        let usage = await ledger.usage()
        expectNoDifference(operations, ["next"]); expectNoDifference(record?.generation, 2)
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func alreadyCancelledTurnCanPersistItsNativeTerminalCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-terminal-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), gate = QuotaWriteGate()
        let date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(messages: [.init(role: .user, text: "Keep accepted input", createdAt: date),
            .init(role: .assistant, text: "", createdAt: date, deliveryStatus: .streaming,
                toolActivities: [.init(id: "settings", name: "update_state")])], updatedAt: date)
        try await store.save([original])
        var retired = original
        retired.messages[1].deliveryStatus = .cancelled
        retired.messages[1].toolActivities[0].status = .failed
        retired.messages[1].toolActivities[0].result = "Cancelled"
        let terminal = retired
        let cleanup = Task {
            await gate.wait()
            #expect(Task.isCancelled)
            try await writer.perform(scope: "conversation", key: original.id.uuidString, data: JSONEncoder().encode(terminal)) {
                try await store.upsert(terminal, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
            }
        }
        defer { cleanup.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        cleanup.cancel(); await gate.open()
        try await cleanup.value
        let saved = try await store.conversation(id: original.id), usage = await ledger.usage()
        expectNoDifference(saved, terminal); expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["turn-ABA", "account-ABA", "binding-ABA", "account-binding-ABA", "hidden-ABA", "other-chat", "unchanged"], [false, true])
    func queuedBoundWriteKeepsItsOriginalCommitFence(mutation: String, historyComplete: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let account = AgentWorkflowExecutionScope(), turn = AgentWorkflowExecutionScope()
        let originalLease = try turn.capture(inheriting: account.capture())
        let bindingLease = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID,
            agentID: f.binding.agentID, conversationID: f.original.id)
        defer { bindingLease.close() }
        let expectedComplete = completedProposal(f, historyComplete: true)
        var window = expectedComplete
        if !historyComplete { window.messages = Array(window.messages.suffix(4)) }
        let proposed = window, loaded = Set(proposed.messages.map(\.id))
        let queued = Task {
            await probe.start()
            do {
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.record("original-attempt")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: loaded, historyComplete: historyComplete,
                        expectedBinding: f.binding, bindingLease: bindingLease, commit: { try originalLease.commit($0) })
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { queued.cancel() }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        var peer = f.peer
        switch mutation {
        case "turn-ABA": turn.invalidate(); _ = try turn.capture(inheriting: account.capture())
        case "account-ABA": account.suspend(); account.resume(); _ = try account.capture()
        case "binding-ABA", "account-binding-ABA", "hidden-ABA":
            var changed = f.original
            if mutation == "binding-ABA" { changed.agentBinding = nil }
            else if mutation == "hidden-ABA" { changed.hiddenAt = Date(timeIntervalSince1970: 1_050) }
            else { changed.agentBinding = .init(accountID: "different-account", agentID: f.binding.agentID) }
            try await f.store.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true)
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
        case "other-chat":
            peer.title = "Unrelated chat renamed while queued"
            try await f.store.upsert(peer, replacingLoadedMessageIDs: [], historyComplete: true)
        default: break
        }
        let revoked = !["other-chat", "unchanged"].contains(mutation)
        expectNoDifference(originalLease.isActive && bindingLease.isActive, !revoked)
        let before = try await f.store.conversation(id: f.original.id), readBefore = try await f.store.unreadState(conversationID: f.original.id)
        await gate.open(); try await first.value
        if revoked { await #expect(throws: CancellationError.self) { try await queued.value } }
        else { try await queued.value }
        let after = try await f.store.conversation(id: f.original.id), operations = await probe.operations
        let record = await f.ledger.record(scope: "conversation", key: f.key), usage = await f.ledger.usage()
        expectNoDifference(operations, ["original-attempt"])
        expectNoDifference(record?.generation, revoked ? 1 : 2); expectNoDifference(usage.reservationCount, 0)
        if revoked {
            expectNoDifference(after, before)
            let readAfter = try await f.store.unreadState(conversationID: f.original.id)
            expectNoDifference(readAfter, readBefore)
        } else { expectNoDifference(after, expectedComplete) }
        let unchangedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(unchangedPeer, peer)
        try await freshBoundSave(f, preserving: try #require(after), account: account)
        expectNoDifference(originalLease.isActive && bindingLease.isActive, !revoked)
    }

    @Test(arguments: ["unchanged", "binding-ABA", "account-ABA"], [false, true])
    func alreadyCancelledQueuedModelWriteCannotBorrowCleanupAdmission(mutation: String, historyComplete: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open(); await entry.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let account = AgentWorkflowExecutionScope(), turn = AgentWorkflowExecutionScope()
        let originalLease = try turn.capture(inheriting: account.capture())
        let bindingLease = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID,
            agentID: f.binding.agentID, conversationID: f.original.id)
        defer { bindingLease.close() }
        let proposed = completedProposal(f, historyComplete: historyComplete)
        let queued = Task {
            await entry.wait()
            #expect(Task.isCancelled)
            await probe.start()
            do {
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.record("cancelled-model-attempt")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(proposed.messages.map(\.id)),
                        historyComplete: historyComplete, expectedBinding: f.binding, bindingLease: bindingLease,
                        commit: { try originalLease.commit($0) })
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { queued.cancel() }
        try await waitUntil { await entry.entered }
        queued.cancel(); await entry.open()
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        if mutation == "binding-ABA" {
            var changed = f.original; changed.agentBinding = nil
            try await f.store.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true)
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
        } else if mutation == "account-ABA" { account.suspend(); account.resume() }
        let before = try await f.store.conversation(id: f.original.id), readBefore = try await f.store.unreadState(conversationID: f.original.id)
        await gate.open(); try await first.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        let saved = try await f.store.conversation(id: f.original.id), readAfter = try await f.store.unreadState(conversationID: f.original.id)
        let operations = await probe.operations, record = await f.ledger.record(scope: "conversation", key: f.key)
        let usage = await f.ledger.usage()
        expectNoDifference(saved, before); expectNoDifference(readAfter, readBefore)
        expectNoDifference(operations, ["cancelled-model-attempt"])
        expectNoDifference(record?.generation, 1); expectNoDifference(usage.reservationCount, 0)
        let peer = try await f.store.conversation(id: f.peer.id); expectNoDifference(peer, f.peer)
        try await freshBoundSave(f, preserving: try #require(saved), account: account)
    }

    private func freshBoundSave(_ f: BoundFixture, preserving previous: Conversation, account: AgentWorkflowExecutionScope) async throws {
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture(inheriting: account.capture())
        let binding = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID, agentID: f.binding.agentID,
            conversationID: f.original.id)
        defer { binding.close() }
        var fresh = previous
        fresh.messages.append(.init(role: .assistant, text: "FRESH_BOUND_SAVE", createdAt: Date(timeIntervalSince1970: 1_200)))
        fresh.updatedAt = Date(timeIntervalSince1970: 1_200)
        let request = fresh
        try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(request)) {
            try await f.store.upsert(request, replacingLoadedMessageIDs: Set(previous.messages.map(\.id)), historyComplete: true,
                expectedBinding: f.binding, bindingLease: binding, commit: { try lease.commit($0) })
        }
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(saved, request); expectNoDifference(replica.snapshot.messages, request.messages)
        let usage = await f.ledger.usage(); expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["same-owner", "binding-changed", "newer-terminal", "missing-chat"])
    func queuedNativeCleanupOnlyRetiresItsOriginalDurableRows(mutation: String) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open(); await entry.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let cleanup = Task {
            await entry.wait()
            #expect(Task.isCancelled)
            await probe.start()
            return try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                await probe.record("native-cleanup")
                return try await f.store.retireActivityAcknowledgment(conversationID: f.original.id, runID: f.runID,
                    expectedBinding: f.binding, reviewIDs: ["queued-review"], approvedReviewCards: [f.acceptedReview])
            }
        }
        defer { cleanup.cancel() }
        try await waitUntil { await entry.entered }
        cleanup.cancel(); await entry.open()
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        var latest = f.original
        latest.messages.append(.init(role: .user, text: "New accepted input after cleanup queued", createdAt: Date(timeIntervalSince1970: 1_150)))
        latest.messages.append(.init(role: .assistant, text: "", createdAt: Date(timeIntervalSince1970: 1_151), transcriptCards: [
            .init(lifecycle: .waiting, createdAt: Date(timeIntervalSince1970: 1_151), updatedAt: Date(timeIntervalSince1970: 1_151),
                payload: .autoReview(.init(reviewID: "unrelated-review", title: "Unrelated new pending")))
        ]))
        latest.messages[0].reactions = [.init(emoji: "👍", actorID: "human")]
        let ri = try #require(latest.messages.firstIndex { $0.id == f.runID })
        let ci = try #require(latest.messages.firstIndex { $0.transcriptCards.contains { $0.id == f.acceptedReview.id } })
        if mutation == "binding-changed" { latest.agentBinding = .init(accountID: "different-account", agentID: f.binding.agentID) }
        if mutation == "newer-terminal" {
            latest.messages[ri].deliveryStatus = .succeeded
            latest.messages[ri].toolActivities[0].status = .succeeded
            latest.messages[ri].toolActivities[0].result = "Already completed while cleanup queued"
            latest.messages[ci].transcriptCards[0].lifecycle = .denied
            latest.messages[ci].transcriptCards[0].updatedAt = Date(timeIntervalSince1970: 1_149)
        }
        if mutation == "missing-chat" { try await f.store.delete(id: f.original.id) }
        else { try await f.store.upsert(latest, replacingLoadedMessageIDs: [], historyComplete: true) }
        let readBefore = try await f.store.unreadState(conversationID: f.original.id)
        var expected: Conversation? = mutation == "missing-chat" ? nil : latest
        if mutation == "same-owner" {
            expected?.messages[ri].deliveryStatus = .cancelled
            expected?.messages[ri].toolActivities[0].status = .failed
            expected?.messages[ri].toolActivities[0].result = "Cancelled"
            expected?.messages[ci].transcriptCards[0].lifecycle = .approved
        }
        await gate.open(); try await first.value
        let result = try await cleanup.value
        expectNoDifference(result, ["binding-changed", "missing-chat"].contains(mutation) ? nil : expected)
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), peer = try await reopened.conversation(id: f.peer.id)
        let readAfter = try await reopened.unreadState(conversationID: f.original.id), operations = await probe.operations
        let usage = await f.ledger.usage()
        expectNoDifference(saved, expected); expectNoDifference(peer, f.peer); expectNoDifference(readAfter, readBefore)
        expectNoDifference(operations, ["native-cleanup"]); expectNoDifference(usage.reservationCount, 0)
        if let expected {
            let replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
            expectNoDifference(replica.snapshot.messages, expected.messages)
        }
    }
}
