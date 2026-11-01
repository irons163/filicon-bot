import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconPersistence

private final class BranchCommitGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    func waitUntilEntered() -> Bool { entered.wait(timeout: .now() + 10) == .success }
    func commit(_ operation: () throws -> Void) throws {
        entered.signal()
        guard proceed.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
        try operation()
    }
}

@Suite("Conversation final commit guards")
struct ConversationCommitGuardTests {
    @Test(arguments: [false, true])
    func threadMessageSnapshotProtectsAllLoadedContent(changed: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "thread-snapshot-content-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "conversations.json")
        let store = ConversationStore(fileURL: url), other = ConversationStore(fileURL: url)
        let first = ChatMessage(role: .user, text: "Root", createdAt: Date(timeIntervalSince1970: 1_700_000_000.1234567))
        let second = ChatMessage(role: .assistant, text: "Prior reply", replyToMessageID: first.id, branched: true)
        let original = Conversation(messages: [first, second])
        try await store.save([original])
        var saved = try #require(try await other.conversation(id: original.id))
        if changed {
            saved.messages[1].text = "Edited elsewhere"
            try await other.upsert(saved, replacingLoadedMessageIDs: [first.id, second.id], historyComplete: true)
        }
        var proposed = original
        proposed.messages.append(.init(role: .user, text: "New reply", replyToMessageID: first.id, branched: true))
        if changed {
            await #expect(throws: ConversationSnapshotConflict.self) {
                try await store.upsert(proposed, replacingLoadedMessageIDs: [first.id, second.id], historyComplete: true,
                    protectAgainstUnseenChanges: true, requiredThreadRootID: first.id, expectedThreadMessages: original.messages)
            }
            let after = try #require(try await other.conversation(id: original.id))
            #expect(after.messages[1].text == "Edited elsewhere")
            #expect(!after.messages.contains { $0.text == "New reply" })
        } else {
            try await store.upsert(proposed, replacingLoadedMessageIDs: [first.id, second.id], historyComplete: true,
                protectAgainstUnseenChanges: true, requiredThreadRootID: first.id, expectedThreadMessages: original.messages)
            let after = try #require(try await other.conversation(id: original.id))
            #expect(after.messages.contains { $0.text == "New reply" })
        }
    }

    @Test(arguments: [false, true])
    func protectedUpsertRejectsAReplyMissingFromACompleteSnapshot(historyComplete: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "conversation-unseen-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "conversations.json")
        let store = ConversationStore(fileURL: url), other = ConversationStore(fileURL: url)
        let first = ChatMessage(role: .user, text: "Root")
        let original = Conversation(messages: [first])
        try await store.save([original])
        var changed = original
        let reply = ChatMessage(role: .user, text: "Concurrent reply", replyToMessageID: first.id, branched: true)
        changed.messages.append(reply)
        try await other.upsert(changed, replacingLoadedMessageIDs: [first.id], historyComplete: true)
        var proposed = original
        proposed.messages[0].text = "Local edit"
        if historyComplete {
            await #expect(throws: ConversationSnapshotConflict.self) {
                try await store.upsert(proposed, replacingLoadedMessageIDs: [first.id], historyComplete: true, protectAgainstUnseenChanges: true)
            }
            let saved = try await other.conversation(id: original.id)
            expectNoDifference(saved?.messages.map(\.text), ["Root", "Concurrent reply"])
        } else {
            try await store.upsert(proposed, replacingLoadedMessageIDs: [first.id], historyComplete: false, protectAgainstUnseenChanges: true)
            let saved = try await other.conversation(id: original.id)
            expectNoDifference(saved?.messages.map(\.text), ["Local edit", "Concurrent reply"])
        }
    }

    @Test(.serialized, arguments: ["same", "unrelated", "deleted"])
    func protectedUpsertChecksOtherConnectionInsideWriteTransaction(change: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "conversation-write-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "conversations.json")
        let store = ConversationStore(fileURL: url), other = ConversationStore(fileURL: url)
        let original = Conversation(messages: [.init(role: .user, text: "Root")])
        try await store.save([original])
        _ = try await other.load()
        var proposed = original
        proposed.messages.append(.init(role: .user, text: "Local input"))
        let snapshot = proposed, gate = BranchCommitGate()
        let task = Task.detached {
            try await store.upsert(snapshot, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true,
                protectAgainstUnseenChanges: true, commit: { try gate.commit($0) })
        }
        defer { gate.proceed.signal() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        #expect(entered)
        guard entered else { _ = try? await task.value; return }
        if change == "deleted" { try await other.delete(id: original.id) }
        else if change == "unrelated" { try await other.upsert(.init(title: "Other"), replacingLoadedMessageIDs: [], historyComplete: true) }
        else {
            var edited = original
            edited.messages.append(.init(role: .assistant, text: "Remote reply", replyToMessageID: original.messages[0].id, branched: true))
            try await other.upsert(edited, replacingLoadedMessageIDs: [original.messages[0].id], historyComplete: true)
        }
        let before = try await other.load()
        gate.proceed.signal()
        await #expect(throws: ConversationSnapshotConflict.self) { try await task.value }
        let after = try await other.load()
        expectNoDifference(after, before)
    }

    @Test(.serialized, arguments: ["binding", "hidden", "provider", "model", "reasoning", "deleted", "rename", "messages", "unrelated", "destination"])
    func ordinaryBranchReadsOtherRepositoryChangesAtCommit(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ordinary-branch-commit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "conversations.json")
        let store = ConversationStore(fileURL: url), other = ConversationStore(fileURL: url)
        let original = Conversation(title: "Original", messages: [.init(role: .user, text: "Original text")])
        try await store.save([original])
        _ = try await other.load()
        let branch = Conversation(title: "Independent", messages: [.init(role: .user, text: "Reviewed text")])
        let gate = BranchCommitGate()
        let task = Task.detached {
            try await store.insertIndependentTextBranch(branch, sourceConversationID: original.id,
                sourceProviderID: original.providerID, sourceModelID: original.modelID,
                sourceReasoningEffort: original.reasoningEffort, commit: { try gate.commit($0) })
        }
        defer { gate.proceed.signal() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        #expect(entered)
        guard entered else { _ = try? await task.value; return }
        var changed = original
        switch mode {
        case "binding": changed.agentBinding = .init(accountID: "local", agentID: UUID())
        case "hidden": changed.hiddenAt = Date()
        case "provider": changed.providerID = "other"
        case "model": changed.modelID = "other"
        case "reasoning": changed.reasoningEffort = .high
        case "rename": changed.title = "Renamed elsewhere"
        case "messages": changed.messages.append(.init(role: .assistant, text: "Later"))
        default: break
        }
        if mode == "deleted" { try await other.delete(id: original.id) }
        else if changed != original { try await other.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true) }
        if mode == "unrelated" { try await other.upsert(Conversation(title: "Unrelated"), replacingLoadedMessageIDs: [], historyComplete: true) }
        if mode == "destination" {
            try await other.upsert(Conversation(id: branch.id, title: "Existing destination"), replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let before = try await other.load()
        gate.proceed.signal()
        let succeeded = (try? await task.value) != nil
        #expect(succeeded == ["rename", "messages", "unrelated"].contains(mode))
        let after = try await other.load()
        let existing = succeeded ? after.filter { $0.id != branch.id } : after
        expectNoDifference(existing.sorted { $0.id.uuidString < $1.id.uuidString },
                           before.sorted { $0.id.uuidString < $1.id.uuidString })
        #expect(after.contains { $0.id == branch.id } == (succeeded || mode == "destination"))
    }

    @Test(.serialized, arguments: ["rebind", "hidden", "duplicate", "provider", "model", "reasoning", "deleted", "rename", "messages", "unrelated"])
    func independentBranchReadsOtherRepositoryChangesAtCommit(mode: String) async throws {
        let (root, store, original, binding) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        _ = try await other.load()
        let lease = try await store.leaseUniqueBinding(accountID: binding.accountID, agentID: binding.agentID, conversationID: original.id)
        defer { lease.close() }
        let branch = Conversation(title: "Independent", messages: [.init(role: .user, text: "Reviewed text")])
        let gate = BranchCommitGate()
        let task = Task.detached {
            try await store.insertIndependentTextBranch(branch, sourceBindingLease: lease,
                sourceProviderID: original.providerID, sourceModelID: original.modelID,
                sourceReasoningEffort: original.reasoningEffort, commit: { try gate.commit($0) })
        }
        defer { gate.proceed.signal() }
        let entered = await Task.detached { gate.waitUntilEntered() }.value
        #expect(entered)
        guard entered else { _ = try? await task.value; return }
        var changed = original
        switch mode {
        case "rebind": changed.agentBinding = .init(accountID: "other", agentID: binding.agentID)
        case "hidden": changed.hiddenAt = Date()
        case "provider": changed.providerID = "other"
        case "model": changed.modelID = "other"
        case "reasoning": changed.reasoningEffort = .high
        case "rename": changed.title = "Renamed in another repository"
        case "messages": changed.messages.append(.init(role: .user, text: "Later message"))
        default: break
        }
        if mode == "deleted" { try await other.delete(id: original.id) }
        else if changed != original { try await other.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true) }
        if mode == "duplicate" {
            var duplicate = Conversation(title: "Duplicate owner"); duplicate.agentBinding = binding
            try await other.upsert(duplicate, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        if mode == "unrelated" {
            try await other.upsert(Conversation(title: "Concurrent unrelated chat"), replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let before = try await other.load()
        gate.proceed.signal()
        let succeeded = (try? await task.value) != nil
        #expect(succeeded == ["rename", "messages", "unrelated"].contains(mode))
        let after = try await other.load()
        expectNoDifference(after.filter { $0.id != branch.id }.sorted { $0.id.uuidString < $1.id.uuidString },
                           before.sorted { $0.id.uuidString < $1.id.uuidString })
        #expect(after.contains { $0.id == branch.id } == succeeded)
    }

    private func fixture() async throws -> (URL, ConversationStore, Conversation, DirectConversationAgentBinding) {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-commit-guard-\(UUID())")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let binding = DirectConversationAgentBinding(accountID: "local",
            agentID: UUID(uuidString: "00000000-0000-0000-0000-000000000071")!)
        var conversation = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000000072")!,
            title: "Commit fixture", messages: [.init(id: UUID(uuidString: "00000000-0000-0000-0000-000000000073")!,
                role: .user, text: "Original", createdAt: Date(timeIntervalSince1970: 1_000))],
            updatedAt: Date(timeIntervalSince1970: 1_000))
        conversation.agentBinding = binding
        try await store.save([conversation])
        return (root, store, conversation, binding)
    }

    @Test(arguments: ["unchanged", "rename", "messages", "rebind", "hidden", "duplicate", "provider", "model", "reasoning", "closed", "forged", "existing-id", "bound-destination"])
    func independentBranchCommitRequiresTheOriginalUniqueSourceLease(mode: String) async throws {
        let (root, store, original, binding) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceLease = try await store.leaseUniqueBinding(accountID: binding.accountID, agentID: binding.agentID, conversationID: original.id)
        defer { sourceLease.close() }
        var current = original
        switch mode {
        case "rename": current.title = "Renamed"
        case "messages": current.messages.append(.init(role: .user, text: "Later"))
        case "rebind": current.agentBinding = .init(accountID: "other", agentID: binding.agentID)
        case "hidden": current.hiddenAt = Date()
        case "provider": current.providerID = "other"
        case "model": current.modelID = "other"
        case "reasoning": current.reasoningEffort = .high
        default: break
        }
        if current != original { try await store.upsert(current, replacingLoadedMessageIDs: [], historyComplete: true) }
        if mode == "duplicate" {
            var duplicate = Conversation(title: "Duplicate owner"); duplicate.agentBinding = binding
            try await store.upsert(duplicate, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        if mode == "closed" { sourceLease.close() }
        let lease = mode == "forged" ? ConversationBindingLease(conversationID: original.id, binding: binding) : sourceLease
        var branch = Conversation(id: mode == "existing-id" ? original.id : UUID(), title: "Independent",
            messages: [.init(role: .user, text: "Reviewed text")])
        if mode == "bound-destination" { branch.agentBinding = binding }
        let proposed = branch
        let before = try await store.load()
        let succeeds = ["unchanged", "rename", "messages"].contains(mode)
        if succeeds {
            try await store.insertIndependentTextBranch(proposed, sourceBindingLease: lease,
                sourceProviderID: original.providerID, sourceModelID: original.modelID,
                sourceReasoningEffort: original.reasoningEffort, commit: { try $0() })
            #expect(try await store.conversation(id: proposed.id)?.messages.map(\.text) == ["Reviewed text"])
            #expect(sourceLease.isActive)
        } else {
            await #expect(throws: CancellationError.self) {
                try await store.insertIndependentTextBranch(proposed, sourceBindingLease: lease,
                    sourceProviderID: original.providerID, sourceModelID: original.modelID,
                    sourceReasoningEffort: original.reasoningEffort, commit: { try $0() })
            }
            let after = try await store.load()
            expectNoDifference(after, before)
        }
    }

    @Test(arguments: [false, true])
    func cancellationAtTheFinalWriteCannotCommitToCanonicalOrReplica(historyComplete: Bool) async throws {
        let (root, store, original, binding) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        var proposed = original
        proposed.messages[0].text = "Must not commit"
        await #expect(throws: CancellationError.self) {
            try await store.upsert(proposed, replacingLoadedMessageIDs: Set(original.messages.map(\.id)),
                historyComplete: historyComplete, expectedBinding: binding, commit: { write in
                    scope.invalidate()
                    try lease.commit(write)
                })
        }
        let canonical = try await store.conversation(id: original.id)
        expectNoDifference(canonical, original)
        let replica = try await store.subscribeTranscript(conversationID: original.id)
        expectNoDifference(replica.snapshot.messages, original.messages)
    }

    @Test(arguments: ["account", "agent", "provider", "model", "reasoning", "deleted"])
    func delayedWriteCannotResurrectDeletedOrReboundConversation(change: String) async throws {
        let (root, store, original, binding) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var current = original
        switch change {
        case "account": current.agentBinding = .init(accountID: "other", agentID: binding.agentID)
        case "agent": current.agentBinding = .init(accountID: "local", agentID: UUID())
        case "provider": current.providerID = "other"
        case "model": current.modelID = "other"
        case "reasoning": current.reasoningEffort = .high
        default: break
        }
        if change == "deleted" { try await store.delete(id: original.id) }
        else { try await store.upsert(current, replacingLoadedMessageIDs: [], historyComplete: true) }
        var delayed = original
        delayed.messages[0].text = "Stale background response"
        await #expect(throws: CancellationError.self) {
            try await store.upsert(delayed, replacingLoadedMessageIDs: Set(original.messages.map(\.id)),
                historyComplete: false, expectedBinding: binding)
        }
        let canonical = try await store.conversation(id: original.id)
        expectNoDifference(canonical, change == "deleted" ? nil : current)
    }
}
