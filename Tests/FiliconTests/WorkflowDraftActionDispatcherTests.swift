import Foundation
import Testing
import FiliconAgents
import FiliconDomain
import FiliconPersistence
import FiliconVoice
@testable import FiliconAppServices

@Suite("Reviewed workflow draft execution")
struct WorkflowActionDispatcherTests {
    private struct Fixture {
        let root: URL
        let agent: UUID
        let conversation: Conversation
        let repository: ConversationRepository
        let scope: AgentWorkflowExecutionScope
        let request: AgentWorkflowActionRequest
        let prepared: PreparedWorkflowAction
        let coordinator: WorkflowActionReviewCoordinator
        let drafts: ComposerDraftStore
        let dispatcher: WorkflowActionDispatcher
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-draft-execution-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let agent = UUID(), scope = AgentWorkflowExecutionScope()
        var conversation = Conversation(title: "Target")
        conversation.agentBinding = .init(accountID: "local", agentID: agent)
        let repository = try ConversationRepository(databaseURL: root.appending(path: "chats.sqlite3"))
        try await repository.save([conversation])
        let observation = try #require(try await repository.observeUniqueUnreadState(accountID: "local", agentID: agent))
        let json = "{\"conversation_id\":\"\(conversation.id.uuidString)\",\"text\":\"Reviewed draft\"}"
        let workflow = try AgentWorkflow(id: "example", agentID: agent, name: "Example",
            steps: [.action(name: "create_draft", payload: json)]).validated()
        let file = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: file, options: .atomic)
        let workflows = try AgentWorkflowStore(persistenceURL: file)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .createDraft,
            payload: json, priorOutputs: [], agentID: agent, generation: 1, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: try #require(try await workflows.verifiedSnapshot().definitionLease))
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let destination = try WorkflowActionDestinationFence(plan: plan, observation: observation)
        let prepared = PreparedWorkflowAction(plan: plan, destination: destination)
        let coordinator = WorkflowActionReviewCoordinator(), drafts = ComposerDraftStore(url: root.appending(path: "drafts.json"))
        let dispatcher = WorkflowActionDispatcher(coordinator: coordinator, drafts: drafts, prepare: { _ in prepared })
        return Fixture(root: root, agent: agent, conversation: conversation, repository: repository, scope: scope,
                       request: request, prepared: prepared, coordinator: coordinator, drafts: drafts, dispatcher: dispatcher)
    }

    private func review(_ coordinator: WorkflowActionReviewCoordinator) async throws -> WorkflowActionPendingReview {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let first = await coordinator.pendingReviews().first { return first }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkflowActionReviewError.unavailable
    }

    @Test func approvedExactActionStagesWithoutReplacingCurrentDraft() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let current = ComposerDraft(text: "User is editing", replyToMessageID: UUID())
        try await f.drafts.save(current, for: f.conversation.id, accountID: "local")
        let waiting = Task { await f.dispatcher.authorize(f.request) }
        defer { waiting.cancel() }
        let pending = try await review(f.coordinator)
        #expect(pending.plan == f.prepared.plan && pending.destination == f.prepared.destination)
        try await f.coordinator.resolve(pending, approve: true)
        #expect(await waiting.value)
        #expect(try await f.dispatcher.perform(f.request) == "Draft saved for review.")
        #expect(try await f.drafts.snapshot(for: f.conversation.id, accountID: "local") == current)
        #expect(try await f.drafts.preservedDrafts(for: f.conversation.id, accountID: "local").map(\.draft.text) == ["Reviewed draft"])
        await #expect(throws: (any Error).self) { _ = try await f.dispatcher.perform(f.request) }
    }

    @Test(arguments: ["deny", "account", "account-transition", "destination", "definition", "changed-request"])
    func deniedOrStaleApprovalNeverWrites(scenario: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let waiting = Task { await f.dispatcher.authorize(f.request) }
        defer { waiting.cancel() }
        let pending = try await review(f.coordinator)
        if scenario == "deny" {
            try await f.coordinator.resolve(pending, approve: false)
            #expect(await !waiting.value)
        } else {
            try await f.coordinator.resolve(pending, approve: true)
            #expect(await waiting.value)
            var request = f.request
            switch scenario {
            case "account": f.scope.invalidate()
            case "account-transition":
                f.scope.invalidate()
                await f.coordinator.transitionAccount(to: "different")
                await f.dispatcher.clearAuthorizations()
            case "destination":
                var changed = f.conversation; changed.agentBinding = .init(accountID: "other", agentID: UUID())
                try await f.repository.save([changed]); try await f.repository.save([f.conversation])
            case "definition":
                try "changed".write(to: f.root.appending(path: "workflows.json"), atomically: true, encoding: .utf8)
            default: request.payload = #"{"conversation_id":"00000000-0000-0000-0000-000000000000","text":"Other"}"#
            }
            await #expect(throws: (any Error).self) { _ = try await f.dispatcher.perform(request) }
        }
        #expect(try await f.drafts.preservedDrafts(for: f.conversation.id, accountID: "local").isEmpty)
    }

    @Test func unsupportedActionsAndUnboundRequestsFailClosed() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var request = f.request; request.action = .notify
        #expect(await !f.dispatcher.authorize(request))
        request = f.request; request.definitionLease = nil
        #expect(await !f.dispatcher.authorize(request))
        await #expect(throws: (any Error).self) { _ = try await f.dispatcher.perform(f.request) }
    }
}

private final class WorkflowNotificationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AgentWorkflowActionPayload] = []
    var values: [AgentWorkflowActionPayload] { lock.withLock { stored } }
    func submit(_ plan: AgentWorkflowActionReviewPlan) throws {
        try plan.commitFenced { lock.withLock { stored.append(plan.payload) } }
    }
}

@Suite("Reviewed workflow notifications")
struct WorkflowNotificationActionTests {
    @Test(arguments: ["approve", "deny", "cancel", "definition"])
    func exactNotificationRequiresOneLiveApproval(scenario: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-notification-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = UUID(), scope = AgentWorkflowExecutionScope()
        let json = #"{"title":"Exact title","body":"Exact notification body"}"#
        let workflow = try AgentWorkflow(id: "notify", agentID: agent, name: "Notify",
                                         steps: [.action(name: "notify", payload: json)]).validated()
        let url = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: url, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: url)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .notify,
            payload: json, priorOutputs: [], agentID: agent, generation: 1, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: try #require(try await store.verifiedSnapshot().definitionLease))
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let coordinator = WorkflowActionReviewCoordinator(), probe = WorkflowNotificationProbe()
        let dispatcher = WorkflowActionDispatcher(coordinator: coordinator,
            drafts: ComposerDraftStore(url: root.appending(path: "drafts.json")),
            prepare: { _ in PreparedWorkflowAction(plan: plan) }, notify: { try probe.submit($0) })
        let waiter = Task { await dispatcher.authorize(request) }
        defer { waiter.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        var reviews: [WorkflowActionPendingReview] = []
        while reviews.isEmpty, ContinuousClock.now < deadline {
            reviews = await coordinator.pendingReviews()
            if reviews.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        let review = try #require(reviews.first)
        #expect(review.plan.payload == .notification(title: "Exact title", body: "Exact notification body"))
        #expect(review.destination == nil)
        if scenario == "deny" {
            try await coordinator.resolve(review, approve: false)
            #expect(await !waiter.value)
        } else {
            try await coordinator.resolve(review, approve: true)
            #expect(await waiter.value)
            if scenario == "cancel" { scope.invalidate() }
            if scenario == "definition" { try "changed".write(to: url, atomically: true, encoding: .utf8) }
            if scenario == "approve" {
                #expect(try await dispatcher.perform(request) == "Notification submitted.")
                await #expect(throws: (any Error).self) { _ = try await dispatcher.perform(request) }
            } else {
                await #expect(throws: (any Error).self) { _ = try await dispatcher.perform(request) }
            }
        }
        #expect(probe.values == (scenario == "approve" ? [.notification(title: "Exact title", body: "Exact notification body")] : []))
    }
}
