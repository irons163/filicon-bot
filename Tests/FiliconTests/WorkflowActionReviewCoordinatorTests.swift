import Foundation
import Testing
import FiliconAgents
@testable import FiliconAppServices

@Suite("Workflow action approval")
struct WorkflowActionReviewCoordinatorTests {
    private func plan(runID: UUID = UUID(), account: String = "local", body: String = "Body",
                      scope: AgentWorkflowExecutionScope = AgentWorkflowExecutionScope()) throws -> AgentWorkflowActionReviewPlan {
        let agent = UUID(), json = "{\"title\":\"Title\",\"body\":\"\(body)\"}"
        let workflow = AgentWorkflow(id: "workflow", agentID: agent, name: "Workflow",
                                     steps: [.action(name: "notify", payload: json)])
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: runID, action: .notify,
            payload: json, priorOutputs: [], agentID: agent, generation: 1, stepIndex: 0,
            workflow: workflow, executionLease: try scope.capture())
        return try AgentWorkflowActionReviewPlan(accountID: account, request: request)
    }

    private func pending(_ coordinator: WorkflowActionReviewCoordinator, count: Int = 1) async throws -> [WorkflowActionPendingReview] {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let reviews = await coordinator.pendingReviews()
            if reviews.count == count { return reviews }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkflowActionReviewError.unavailable
    }

    @Test func approvalIsExactAndSingleUse() async throws {
        let coordinator = WorkflowActionReviewCoordinator(), action = try plan()
        let waiter = Task { try await coordinator.request(action) }
        defer { waiter.cancel() }
        let review = try #require(await pending(coordinator).first)
        #expect(review.plan == action)
        try await coordinator.resolve(review, approve: true)
        try await waiter.value
        try await coordinator.consume(action)
        await #expect(throws: WorkflowActionReviewError.stale) { try await coordinator.consume(action) }
        await #expect(throws: WorkflowActionReviewError.stale) { try await coordinator.resolve(review, approve: true) }
    }

    @Test func denialCancellationAndExpiryNeverGrant() async throws {
        for scenario in ["deny", "cancel", "expire"] {
            let coordinator = WorkflowActionReviewCoordinator(), action = try plan()
            let waiter = Task { try await coordinator.request(action, lifetime: scenario == "expire" ? 0.3 : 10) }
            defer { waiter.cancel() }
            let review = try #require(await pending(coordinator).first)
            if scenario == "deny" { try await coordinator.resolve(review, approve: false) }
            if scenario == "cancel" { waiter.cancel() }
            await #expect(throws: (any Error).self) { try await waiter.value }
            await #expect(throws: (any Error).self) { try await coordinator.consume(action) }
            await #expect(throws: (any Error).self) { try await coordinator.resolve(review, approve: true) }
        }
    }

    @Test func accountTransitionCancelsPendingEvenForSameAccount() async throws {
        for account in ["local", "different"] {
            let coordinator = WorkflowActionReviewCoordinator(), action = try plan()
            let waiter = Task { try await coordinator.request(action) }
            defer { waiter.cancel() }
            let review = try #require(await pending(coordinator).first)
            await coordinator.transitionAccount(to: account)
            await #expect(throws: (any Error).self) { try await waiter.value }
            await #expect(throws: (any Error).self) { try await coordinator.resolve(review, approve: true) }
            await #expect(throws: (any Error).self) { try await coordinator.consume(action) }
        }
    }

    @Test func revocationAfterApprovalAndDifferentPlanCannotUseGrant() async throws {
        let scope = AgentWorkflowExecutionScope(), coordinator = WorkflowActionReviewCoordinator()
        let action = try plan(scope: scope)
        let waiter = Task { try await coordinator.request(action) }
        defer { waiter.cancel() }
        let review = try #require(await pending(coordinator).first)
        try await coordinator.resolve(review, approve: true)
        try await waiter.value
        scope.invalidate()
        await #expect(throws: (any Error).self) { try await coordinator.consume(action) }

        let coordinator2 = WorkflowActionReviewCoordinator(), runID = UUID()
        let original = try plan(runID: runID), changed = try plan(runID: runID, body: "Changed")
        let waiter2 = Task { try await coordinator2.request(original) }
        defer { waiter2.cancel() }
        let review2 = try #require(await pending(coordinator2).first)
        try await coordinator2.resolve(review2, approve: true)
        try await waiter2.value
        await #expect(throws: (any Error).self) { try await coordinator2.consume(changed) }
        await #expect(throws: (any Error).self) { try await coordinator2.consume(original) }
    }

    @Test func separateRunsCanBeApprovedIndependently() async throws {
        let coordinator = WorkflowActionReviewCoordinator(), first = try plan(), second = try plan()
        let a = Task { try await coordinator.request(first) }, b = Task { try await coordinator.request(second) }
        defer { a.cancel(); b.cancel() }
        let reviews = try await pending(coordinator, count: 2)
        let firstReview = try #require(reviews.first { $0.plan == first })
        let secondReview = try #require(reviews.first { $0.plan == second })
        try await coordinator.resolve(firstReview, approve: true)
        try await coordinator.resolve(secondReview, approve: false)
        try await a.value
        await #expect(throws: (any Error).self) { try await b.value }
        try await coordinator.consume(first)
        await #expect(throws: (any Error).self) { try await coordinator.consume(second) }
    }

    @Test func oneActionPerWorkflowCanAwaitReviewWithoutUnboundedGrowth() async throws {
        let coordinator = WorkflowActionReviewCoordinator()
        let actions = try (0..<AgentWorkflowLimits.maximumWorkflows).map { _ in try plan() }
        let waiters = actions.map { action in Task { try await coordinator.request(action) } }
        defer { for waiter in waiters { waiter.cancel() } }
        let reviews = try await pending(coordinator, count: AgentWorkflowLimits.maximumWorkflows)
        #expect(Set(reviews.map(\.plan)) == Set(actions))
        await #expect(throws: WorkflowActionReviewError.unavailable) {
            try await coordinator.request(plan())
        }
        for waiter in waiters { waiter.cancel() }
        for waiter in waiters { _ = await waiter.result }
        #expect(await coordinator.pendingReviews().isEmpty)
    }
}

private actor WorkflowDefinitionDispatchProbe: AgentWorkflowActionAuthorizing, AgentWorkflowActionHandling, AgentWorkflowPromptExecuting {
    private(set) var requests: [AgentWorkflowActionRequest] = []
    private(set) var plans: [AgentWorkflowActionReviewPlan] = []
    func authorize(_ request: AgentWorkflowActionRequest) async -> Bool { true }
    func perform(_ request: AgentWorkflowActionRequest) async throws -> String {
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        try plan.commitFenced {}
        requests.append(request); plans.append(plan)
        return "recorded"
    }
    func executePrompt(_ request: AgentWorkflowPromptRequest) async throws -> String { "prompt" }
}

@Suite("Workflow definition dispatch")
struct WorkflowDefinitionDispatchTests {
    @Test(arguments: ["manual", "event", "schedule", "replay"])
    func actionReceivesExactDurableSnapshotForEveryDispatch(route: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-definition-dispatch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "workflows.json"), agent = UUID()
        let json = #"{"title":"Title","body":"Body"}"#
        let trigger: AgentWorkflowTrigger = route == "event" ? .event("push") : (route == "schedule" ? .schedule("0 9 * * *") : .manual)
        let workflow = try AgentWorkflow(id: "example", agentID: agent, name: "Example", trigger: trigger,
                                         steps: [.action(name: "notify", payload: json)]).validated()
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: url, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: url)
        let probe = WorkflowDefinitionDispatchProbe()
        let executor = AuthorizedAgentWorkflowExecutor(promptExecutor: probe, actionAuthorizer: probe, actionHandler: probe)
        let service = WorkflowService(store: store, runtime: AgentWorkflowRuntime(executor: executor))
        let runs: [AgentWorkflowRun]
        switch route {
        case "event": runs = try await service.dispatchEvent("push")
        case "schedule": runs = try await service.dispatchSchedule("0 9 * * *")
        case "replay":
            let first = try await service.runNow(id: workflow.id)
            runs = [try await service.replay(runID: first.id)]
        default: runs = [try await service.runNow(id: workflow.id)]
        }
        #expect(runs.map(\.status) == [.succeeded])
        let action = try #require(await probe.requests.last)
        let definition = try #require(action.definitionLease)
        try definition.check()
        let review = try #require(await probe.plans.last)
        #expect(throws: CancellationError.self) { try review.commitFenced { "run ended" } }
        try "changed".write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: AgentWorkflowError.concurrentUpdate) { try definition.check() }
    }
}
