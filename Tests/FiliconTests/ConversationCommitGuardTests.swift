import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Conversation final commit guards")
struct ConversationCommitGuardTests {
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
