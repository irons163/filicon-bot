import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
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
}
