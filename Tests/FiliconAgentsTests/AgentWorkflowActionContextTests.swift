import Foundation
import Testing
@testable import FiliconAgents

private struct UnexpectedWorkflowPrompt: AgentWorkflowPromptExecuting {
    func executePrompt(_ request: AgentWorkflowPromptRequest) async throws -> String {
        Issue.record("This action test must not execute a prompt")
        return ""
    }
}

private actor WorkflowActionContextProbe: AgentWorkflowActionAuthorizing, AgentWorkflowActionHandling {
    private(set) var reviewed: [AgentWorkflowActionRequest] = []
    private(set) var handled: [AgentWorkflowActionRequest] = []
    func authorize(_ request: AgentWorkflowActionRequest) async -> Bool { reviewed.append(request); return true }
    func perform(_ request: AgentWorkflowActionRequest) async throws -> String {
        try request.executionLease?.check()
        handled.append(request)
        return "handled"
    }
}

@Suite("Workflow action review context")
struct AgentWorkflowActionContextTests {
    @Test func reviewAndHandlerReceiveTheExactExecutionContext() async throws {
        let agent = UUID(), run = UUID(), previous = UUID()
        let reference = AgentWorkflow(id: "reference", name: "Reference", steps: [.prompt("Referenced recipe")])
        let workflow = AgentWorkflow(id: "owner", agentID: agent, name: "Owner",
                                     steps: [.prompt("First"), .action(name: "notify", payload: "exact payload")])
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        let probe = WorkflowActionContextProbe()
        let executor = AuthorizedAgentWorkflowExecutor(promptExecutor: UnexpectedWorkflowPrompt(), actionAuthorizer: probe, actionHandler: probe)
        let request = AgentWorkflowStepRequest(workflowID: workflow.id, agentID: agent, runID: run, generation: 42,
            stepIndex: 1, step: workflow.steps[1], referencedWorkflows: [reference], priorOutputs: ["previous output"],
            executionLease: lease, workflow: workflow, origin: .replay(previous))
        #expect(try await executor.execute(request) == "handled")
        let reviewed = try #require(await probe.reviewed.first)
        #expect(reviewed.workflowID == workflow.id && reviewed.agentID == agent && reviewed.runID == run)
        #expect(reviewed.generation == 42 && reviewed.stepIndex == 1 && reviewed.workflow == workflow)
        #expect(reviewed.origin == .replay(previous) && reviewed.action == .notify && reviewed.payload == "exact payload")
        #expect(reviewed.referencedWorkflows == [reference] && reviewed.priorOutputs == ["previous output"])
        #expect(reviewed.executionLease == lease)
        #expect(await probe.handled == [reviewed])
    }

    @Test func typedPayloadsPreserveExactReviewedContent() throws {
        let conversation = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
        #expect(try AgentWorkflowActionPayload.parse(action: .notify, json: #"{"title":"Attention","body":"Line 1\nLine 2"}"#)
                == .notification(title: "Attention", body: "Line 1\nLine 2"))
        #expect(try AgentWorkflowActionPayload.parse(action: .createDraft,
            json: #"{"conversation_id":"00000000-0000-0000-0000-000000000042","text":"Draft {{previous}}"}"#)
                == .draft(conversationID: conversation, text: "Draft {{previous}}"))
        #expect(try AgentWorkflowActionPayload.parse(action: .appendTranscriptNote,
            json: #"{"text":"Local note","conversation_id":"00000000-0000-0000-0000-000000000042"}"#)
                == .transcriptNote(conversationID: conversation, text: "Local note"))
    }

    @Test(arguments: [
        #"{"title":"a","body":"b","extra":"c"}"#,
        #"{"title":"a","body":"b","body":"c"}"#,
        #"{"title":"a","body":"b","\u0062ody":"c"}"#,
        #"{"title":"a","body":true}"#,
        #"{"title":"a","body":null}"#,
        #"{"title":"a","body":"b"} trailing"#,
        #"["a","b"]"#,
        #"{"title":" ","body":"b"}"#,
        #"{"title":"a","body":""}"#,
        #"{"title":"a","body":"\u0000"}"#,
    ])
    func notificationPayloadRejectsAmbiguityAndUnsafeText(json: String) {
        #expect(throws: (any Error).self) { try AgentWorkflowActionPayload.parse(action: .notify, json: json) }
    }

    @Test(arguments: [
        #"{"conversation_id":"not-a-uuid","text":"x"}"#,
        #"{"conversation_id":"00000000-0000-0000-0000-000000000042","text":"x","replace":"true"}"#,
        #"{"conversation_id":"00000000-0000-0000-0000-000000000042","text":" "}"#,
        #"{"conversation_id":"00000000-0000-0000-0000-000000000042","text":"x","text":"y"}"#,
    ], [AgentWorkflowAllowedAction.createDraft, .appendTranscriptNote])
    func conversationPayloadRejectsMalformedOrExtraAuthority(json: String, action: AgentWorkflowAllowedAction) {
        #expect(throws: (any Error).self) { try AgentWorkflowActionPayload.parse(action: action, json: json) }
    }

    @Test func reviewPlanBindsTheActualRecipeStepAndExecutionLease() throws {
        let agent = UUID(), scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        let json = #"{"title":"Notice","body":"Exact text"}"#
        let workflow = AgentWorkflow(id: "owner", agentID: agent, name: "Owner", steps: [.action(name: "notify", payload: json)])
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .notify,
            payload: json, priorOutputs: [], agentID: agent, generation: 3, stepIndex: 0,
            workflow: workflow, executionLease: lease)
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        #expect(plan.payload == .notification(title: "Notice", body: "Exact text"))
        #expect(plan.request == request && plan.accountID == "local")
        try plan.checkExecutionLease()
        scope.invalidate()
        #expect(throws: CancellationError.self) { try plan.checkExecutionLease() }
        #expect(throws: CancellationError.self) { try AgentWorkflowActionReviewPlan(accountID: "local", request: request) }
    }

    @Test(arguments: ["missing-workflow", "wrong-agent", "wrong-step", "changed-payload", "zero-generation", "missing-lease", "invalid-account"])
    func reviewPlanRejectsUnboundOrChangedRequests(kind: String) throws {
        let agent = UUID(), scope = AgentWorkflowExecutionScope()
        let json = #"{"title":"Notice","body":"Exact text"}"#
        let workflow = AgentWorkflow(id: "owner", agentID: agent, name: "Owner", steps: [.action(name: "notify", payload: json)])
        var request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .notify,
            payload: json, priorOutputs: [], agentID: agent, generation: 3, stepIndex: 0,
            workflow: workflow, executionLease: try scope.capture())
        var account = "local"
        switch kind {
        case "missing-workflow": request.workflow = nil
        case "wrong-agent": request.agentID = UUID()
        case "wrong-step": request.stepIndex = 1
        case "changed-payload": request.payload = #"{"title":"Notice","body":"Changed"}"#
        case "zero-generation": request.generation = 0
        case "missing-lease": request.executionLease = nil
        default: account = " local "
        }
        #expect(throws: AgentWorkflowActionPayloadError.invalid) { try AgentWorkflowActionReviewPlan(accountID: account, request: request) }
    }
}
