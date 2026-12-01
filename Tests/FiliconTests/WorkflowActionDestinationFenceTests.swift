import Foundation
import Testing
import FiliconAgents
import FiliconDomain
import FiliconPersistence
@testable import FiliconAppServices

@Suite("Workflow action destination fence")
struct WorkflowActionDestinationFenceTests {
    @Test(arguments: ["hide", "rebind", "duplicate", "recreate"])
    func changedAndRestoredConversationCannotReceiveOldAction(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-target-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = UUID(), binding = DirectConversationAgentBinding(accountID: "local", agentID: agent)
        var conversation = Conversation(title: "Target")
        conversation.agentBinding = binding
        let database = root.appending(path: "conversations.sqlite3")
        let first = try ConversationRepository(databaseURL: database), other = try ConversationRepository(databaseURL: database)
        try await first.save([conversation])
        let observation = try #require(try await first.observeUniqueUnreadState(accountID: "local", agentID: agent))
        let json = "{\"conversation_id\":\"\(conversation.id.uuidString)\",\"text\":\"Draft\"}"
        let workflow = try AgentWorkflow(id: "example", agentID: agent, name: "Example",
                                         steps: [.action(name: "create_draft", payload: json)]).validated()
        let file = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: file, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: file), scope = AgentWorkflowExecutionScope()
        let definition = try #require(try await store.verifiedSnapshot().definitionLease)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .createDraft, payload: json,
            priorOutputs: [], agentID: agent, generation: 1, stepIndex: 0, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: definition)
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let fence = try WorkflowActionDestinationFence(plan: plan, observation: observation)
        #expect(try fence.commit { "allowed" } == "allowed")
        let coordinator = WorkflowActionReviewCoordinator()
        await #expect(throws: WorkflowActionReviewError.stale) { try await coordinator.request(plan) }
        let waiter = Task { try await coordinator.request(plan, destination: fence) }
        defer { waiter.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        var reviews: [WorkflowActionPendingReview] = []
        while reviews.isEmpty, ContinuousClock.now < deadline {
            reviews = await coordinator.pendingReviews()
            if reviews.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        let review = try #require(reviews.first)
        #expect(review.destination == fence)
        var changed = conversation
        switch mode {
        case "hide":
            changed.hiddenAt = .now
            try await other.save([changed]); try await other.save([conversation])
        case "rebind":
            changed.agentBinding = .init(accountID: "other", agentID: UUID())
            try await other.save([changed]); try await other.save([conversation])
        case "recreate":
            try await other.delete(id: conversation.id)
            _ = try await other.recreateDeletedConversation(conversation)
        default:
            var duplicate = Conversation(title: "Duplicate")
            duplicate.agentBinding = binding
            try await other.save([conversation, duplicate]); try await other.save([conversation])
        }
        var wrote = false
        #expect(throws: (any Error).self) { try fence.commit { wrote = true } }
        #expect(!wrote)
        await #expect(throws: (any Error).self) { try await coordinator.resolve(review, approve: true) }
        await #expect(throws: (any Error).self) { try await waiter.value }
        await #expect(throws: (any Error).self) { try await coordinator.consume(plan) }
        let freshObservation = try #require(try await other.observeUniqueUnreadState(accountID: "local", agentID: agent))
        let fresh = try WorkflowActionDestinationFence(plan: plan, observation: freshObservation)
        #expect(try fresh.commit { "fresh" } == "fresh")
    }

    @Test func inMemoryObservationCannotAuthorizeDestination() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-target-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = UUID(), conversation = UUID(), scope = AgentWorkflowExecutionScope()
        let json = "{\"conversation_id\":\"\(conversation.uuidString)\",\"text\":\"Draft\"}"
        let workflow = try AgentWorkflow(id: "example", agentID: agent, name: "Example",
                                         steps: [.action(name: "create_draft", payload: json)]).validated()
        let file = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: file, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: file)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .createDraft, payload: json,
            priorOutputs: [], agentID: agent, generation: 1, workflow: workflow, executionLease: try scope.capture(),
            definitionLease: try #require(try await store.verifiedSnapshot().definitionLease))
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let fake = ConversationUnreadObservation(conversationID: conversation,
            binding: .init(accountID: "local", agentID: agent), legacyHiddenAt: nil, state: .init())
        #expect(throws: CancellationError.self) { try WorkflowActionDestinationFence(plan: plan, observation: fake) }
    }
}
