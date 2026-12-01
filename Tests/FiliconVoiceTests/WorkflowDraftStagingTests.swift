import Foundation
import Testing
import FiliconDomain
@testable import FiliconVoice

private final class DraftTestFence: SynchronousExecutionFence, @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    func invalidate() { lock.withLock { valid = false } }
    func check() throws { try commit {} }
    func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        try lock.withLock {
            guard valid else { throw CancellationError() }
            return try operation()
        }
    }
    func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence {
        throw CancellationError()
    }
}

@Suite("Staged workflow drafts")
struct WorkflowDraftStagingTests {
    @Test func dismissedDraftCannotReappearOnRetryAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-drafts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "drafts.json"), conversation = UUID(), id = UUID()
        let fence = DraftTestFence(), draft = ComposerDraft(text: "reviewed draft")
        let first = ComposerDraftStore(url: url)
        #expect(try await first.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence))
        #expect(try await first.discardPreservedDraft(PreservedComposerDraft(id: id, draft: draft), for: conversation, accountID: "local"))
        let stored = try String(contentsOf: ComposerDraftStore.scopedURL(for: url), encoding: .utf8)
        #expect(!stored.contains(draft.text))
        let reopened = ComposerDraftStore(url: url)
        try await reopened.save(ComposerDraft(text: "new editor text"), for: conversation, accountID: "local")
        #expect(try await !reopened.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence))
        #expect(try await reopened.preservedDrafts(for: conversation, accountID: "local").isEmpty)
        #expect(try await reopened.snapshot(for: conversation, accountID: "local").text == "new editor text")
        // The ID remains consumed even if a later caller supplies new content.
        #expect(try await !reopened.stagePreservedDraft(ComposerDraft(text: "different"), id: id, for: conversation, accountID: "local", fence: fence))
        await #expect(throws: ComposerSendJournalError.duplicateDraft) {
            try await reopened.stagePreservedDraft(draft, id: id, for: UUID(), accountID: "local", fence: fence)
        }
        await #expect(throws: ComposerSendJournalError.duplicateDraft) {
            try await reopened.stagePreservedDraft(draft, id: id, for: conversation, accountID: "another", fence: fence)
        }
        try await reopened.remove(for: conversation, accountID: "local")
        #expect(try await !first.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence))
    }

    @Test func concurrentRetryAndDismissalCannotRecreateRemovedDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-drafts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "drafts.json"), conversation = UUID(), id = UUID()
        let first = ComposerDraftStore(url: url), second = ComposerDraftStore(url: url)
        let draft = ComposerDraft(text: "reviewed draft"), fence = DraftTestFence()
        #expect(try await first.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence))
        async let retry = second.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence)
        async let dismissal = first.discardPreservedDraft(PreservedComposerDraft(id: id, draft: draft), for: conversation, accountID: "local")
        #expect(try await !retry)
        #expect(try await dismissal)
        #expect(try await second.preservedDrafts(for: conversation, accountID: "local").isEmpty)
        #expect(try await !second.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: fence))
    }

    @Test func corruptDismissalIDsAreRejectedWithoutOverwritingData() async throws {
        for mode in ["duplicate", "collision", "unscoped"] {
            let root = FileManager.default.temporaryDirectory.appending(path: "workflow-drafts-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appending(path: "drafts.json"), scoped = ComposerDraftStore.scopedURL(for: url)
            let conversation = UUID(), id = UUID(), key = "account:\(Data("local".utf8).base64EncodedString()):\(conversation.uuidString)"
            var record: [String: Any] = ["text": "", "dismissedDraftIDs": [id.uuidString]]
            if mode == "duplicate" { record["dismissedDraftIDs"] = [id.uuidString, id.uuidString] }
            if mode == "collision" { record["preservedDrafts"] = [["id": id.uuidString, "draft": ["text": "saved"]]] }
            let bytes = try JSONSerialization.data(withJSONObject: [mode == "unscoped" ? "unexpected" : key: record])
            try bytes.write(to: scoped)
            let store = ComposerDraftStore(url: url)
            await #expect(throws: ComposerSendJournalError.invalidRecord) {
                try await store.stagePreservedDraft(ComposerDraft(text: "new"), id: UUID(), for: conversation,
                                                    accountID: "local", fence: DraftTestFence())
            }
            #expect(try Data(contentsOf: scoped) == bytes)
        }
    }

    @Test func stagingPreservesActiveAndLegacyDraftsAndIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-drafts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ComposerDraftStore(url: root.appending(path: "drafts.json"))
        let conversation = UUID(), id = UUID(), fence = DraftTestFence()
        let active = ComposerDraft(text: "Active text", replyToMessageID: UUID())
        try await store.save("Older unassigned draft", for: conversation)
        try await store.save(active, for: conversation, accountID: "local")
        let staged = ComposerDraft(text: "Reviewed new draft")
        #expect(try await store.stagePreservedDraft(staged, id: id, for: conversation, accountID: "local", fence: fence))
        #expect(try await !store.stagePreservedDraft(staged, id: id, for: conversation, accountID: "local", fence: fence))
        #expect(try await store.snapshot(for: conversation, accountID: "local") == active)
        #expect(try await store.snapshot(for: conversation).text == "Older unassigned draft")
        let status = try await store.legacyDraftStatus(for: conversation, accountID: "local")
        #expect(status.hasUnassignedDraft)
        #expect(status.preservedDrafts == [PreservedComposerDraft(id: id, draft: staged)])
        await #expect(throws: ComposerSendJournalError.duplicateDraft) {
            try await store.stagePreservedDraft(ComposerDraft(text: "Different"), id: id,
                                                for: conversation, accountID: "local", fence: fence)
        }
        await #expect(throws: ComposerSendJournalError.duplicateDraft) {
            try await store.stagePreservedDraft(staged, id: id, for: UUID(), accountID: "local", fence: fence)
        }
        fence.invalidate()
        await #expect(throws: CancellationError.self) {
            try await store.stagePreservedDraft(ComposerDraft(text: "Rejected"), id: UUID(),
                                                for: conversation, accountID: "local", fence: fence)
        }
        #expect(try await store.legacyDraftStatus(for: conversation, accountID: "local").preservedDrafts == status.preservedDrafts)
    }

    @Test func concurrentInstancesStageSameIDOnce() async throws {
        for createRoot in [true, false] {
            for iteration in 0..<8 {
                do { try await verifyConcurrentStaging(createRoot: createRoot) }
                catch {
                    Issue.record("Concurrent staging failed (precreated: \(createRoot), iteration: \(iteration)): \(error)")
                    throw error
                }
            }
        }
    }

    private func verifyConcurrentStaging(createRoot: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-drafts-\(UUID())")
        if createRoot { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "drafts.json"), conversation = UUID(), id = UUID()
        let a = ComposerDraftStore(url: url), b = ComposerDraftStore(url: url)
        let firstFence = DraftTestFence(), secondFence = DraftTestFence()
        let draft = ComposerDraft(text: "same draft")
        async let first = a.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: firstFence)
        async let second = b.stagePreservedDraft(draft, id: id, for: conversation, accountID: "local", fence: secondFence)
        let results = try await [first, second]
        #expect(results.filter { $0 }.count == 1)
        #expect(try await a.preservedDrafts(for: conversation, accountID: "local") == [PreservedComposerDraft(id: id, draft: draft)])
    }
}
