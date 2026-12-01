import Foundation

/// The complete typed action-step allowlist. Deliberately absent are shell/process
/// execution, URL fetching/opening, tool invocation, and permission changes.
/// A host's shared prompt runner independently requires session and tool consent.
public enum AgentWorkflowAllowedAction: String, CaseIterable, Codable, Hashable, Sendable {
    case notify
    case createDraft = "create_draft"
    case appendTranscriptNote = "append_transcript_note"
}

public struct AgentWorkflowPromptRequest: Hashable, Sendable {
    public var workflowID: String
    public var agentID: UUID?
    public var runID: UUID
    public var workflow: AgentWorkflow?
    public var origin: AgentWorkflowRunOrigin
    public var stepIndex: Int
    public var prompt: String
    public var referencedWorkflows: [AgentWorkflow]
    public var priorOutputs: [String]
    public var executionLease: AgentWorkflowExecutionScope.Lease?
    public var eventSession: AgentWorkflowEventSession?

    public init(workflowID: String, agentID: UUID? = nil, runID: UUID, prompt: String,
                referencedWorkflows: [AgentWorkflow], priorOutputs: [String],
                executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                workflow: AgentWorkflow? = nil, origin: AgentWorkflowRunOrigin = .manual, stepIndex: Int = 0,
                eventSession: AgentWorkflowEventSession? = nil) {
        self.workflowID = workflowID
        self.agentID = agentID
        self.runID = runID
        self.workflow = workflow
        self.origin = origin
        self.stepIndex = stepIndex
        self.prompt = prompt
        self.referencedWorkflows = referencedWorkflows
        self.priorOutputs = priorOutputs
        self.executionLease = executionLease
        self.eventSession = eventSession
    }
}

public protocol AgentWorkflowPromptExecuting: Sendable {
    func executePrompt(_ request: AgentWorkflowPromptRequest) async throws -> String
}

public struct AgentWorkflowActionRequest: Hashable, Sendable {
    public var workflowID: String
    public var agentID: UUID?
    public var runID: UUID
    public var generation: UInt64
    public var stepIndex: Int
    public var workflow: AgentWorkflow?
    public var origin: AgentWorkflowRunOrigin
    public var action: AgentWorkflowAllowedAction
    public var payload: String
    public var referencedWorkflows: [AgentWorkflow]
    public var priorOutputs: [String]
    public var executionLease: AgentWorkflowExecutionScope.Lease?
    public var definitionLease: AgentWorkflowDefinitionLease?

    public init(workflowID: String, runID: UUID, action: AgentWorkflowAllowedAction,
                payload: String, priorOutputs: [String], agentID: UUID? = nil, generation: UInt64 = 0,
                stepIndex: Int = 0, workflow: AgentWorkflow? = nil, origin: AgentWorkflowRunOrigin = .manual,
                referencedWorkflows: [AgentWorkflow] = [], executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                definitionLease: AgentWorkflowDefinitionLease? = nil) {
        self.workflowID = workflowID
        self.agentID = agentID
        self.runID = runID
        self.generation = generation
        self.stepIndex = stepIndex
        self.workflow = workflow
        self.origin = origin
        self.action = action
        self.payload = payload
        self.referencedWorkflows = referencedWorkflows
        self.priorOutputs = priorOutputs
        self.executionLease = executionLease
        self.definitionLease = definitionLease
    }
}

/// Authorization is consulted for every action execution; there is no persisted workflow field
/// that can bypass or expand this authority.
public protocol AgentWorkflowActionAuthorizing: Sendable {
    func authorize(_ request: AgentWorkflowActionRequest) async -> Bool
}

public protocol AgentWorkflowActionHandling: Sendable {
    func perform(_ request: AgentWorkflowActionRequest) async throws -> String
}

public struct DenyAllAgentWorkflowActions: AgentWorkflowActionAuthorizing {
    public init() {}
    public func authorize(_ request: AgentWorkflowActionRequest) async -> Bool { false }
}

/// App-injectable executor that keeps prompts and low-authority actions behind separate interfaces.
/// Action names fail closed against ``AgentWorkflowAllowedAction`` before authorization is asked.
public struct AuthorizedAgentWorkflowExecutor: AgentWorkflowStepExecutor {
    private let promptExecutor: any AgentWorkflowPromptExecuting
    private let actionAuthorizer: any AgentWorkflowActionAuthorizing
    private let actionHandler: any AgentWorkflowActionHandling

    public init(promptExecutor: any AgentWorkflowPromptExecuting,
                actionAuthorizer: any AgentWorkflowActionAuthorizing = DenyAllAgentWorkflowActions(),
                actionHandler: any AgentWorkflowActionHandling) {
        self.promptExecutor = promptExecutor
        self.actionAuthorizer = actionAuthorizer
        self.actionHandler = actionHandler
    }

    public func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        try Task.checkCancellation()
        try request.executionLease?.check()
        switch request.step {
        case .prompt(let prompt):
            return try await promptExecutor.executePrompt(.init(
                workflowID: request.workflowID,
                agentID: request.agentID,
                runID: request.runID,
                prompt: prompt,
                referencedWorkflows: request.referencedWorkflows,
                priorOutputs: request.priorOutputs,
                executionLease: request.executionLease,
                workflow: request.workflow, origin: request.origin, stepIndex: request.stepIndex, eventSession: request.eventSession
            ))
        case .action(let name, let payload):
            guard let action = AgentWorkflowAllowedAction(rawValue: name) else {
                throw AgentWorkflowError.unsupportedAction(name)
            }
            let actionRequest = AgentWorkflowActionRequest(
                workflowID: request.workflowID,
                runID: request.runID,
                action: action,
                payload: payload,
                priorOutputs: request.priorOutputs,
                agentID: request.agentID, generation: request.generation, stepIndex: request.stepIndex,
                workflow: request.workflow, origin: request.origin,
                referencedWorkflows: request.referencedWorkflows, executionLease: request.executionLease,
                definitionLease: request.definitionLease
            )
            guard await actionAuthorizer.authorize(actionRequest) else {
                throw AgentWorkflowError.actionDenied(name)
            }
            try Task.checkCancellation()
            try request.executionLease?.check()
            return try await actionHandler.perform(actionRequest)
        }
    }
}
