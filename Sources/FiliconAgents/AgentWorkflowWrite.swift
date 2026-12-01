import Foundation

public struct AgentWorkflowLibrarySnapshot: Sendable {
    public let revision: UUID
    public let workflows: [AgentWorkflow]
    public let scheduleRevisions: [String: UUID]
    /// Present only on a verified, durable read. Revalidate at the effect itself.
    public let definitionLease: AgentWorkflowDefinitionLease?

    init(revision: UUID, workflows: [AgentWorkflow], definitionLease: AgentWorkflowDefinitionLease? = nil,
         scheduleRevisions: [String: UUID] = [:]) {
        self.revision = revision; self.workflows = workflows; self.definitionLease = definitionLease
        self.scheduleRevisions = scheduleRevisions
    }
}

/// A complete, explicitly reviewed prompt replacement, never arbitrary workflow JSON.
public struct AgentWorkflowWrite: Sendable, Equatable {
    public static let maximumBodyBytes = 8_000
    public let requesterID: UUID
    public let expectedRevision: UUID
    public let previous: AgentWorkflow?
    public let proposed: AgentWorkflow

    public init(requesterID: UUID, expectedRevision: UUID, previous: AgentWorkflow?, proposed: AgentWorkflow) {
        self.requesterID = requesterID; self.expectedRevision = expectedRevision
        self.previous = previous; self.proposed = proposed
    }

    public static func isEditable(_ workflow: AgentWorkflow, by agentID: UUID) -> Bool {
        guard workflow.agentID == agentID, workflow.trigger == .manual,
              workflow.sourceReference == nil, workflow.id != "learn-from-demonstration",
              workflow.steps.count == 1, case .prompt(let body) = workflow.steps[0] else { return false }
        return body.utf8.count <= maximumBodyBytes
    }
}

public enum AgentWorkflowWriteError: LocalizedError, Equatable, Sendable {
    case invalid, unavailable, stale
    public var errorDescription: String? {
        switch self {
        case .invalid: "Workflow write requires name, description and body within the supported limits, with no execution or permission fields."
        case .unavailable: "Only your own local manual single-prompt workflows can be rewritten. Source-linked, managed and other agents' workflows are not writable here."
        case .stale: "The workflow library changed while awaiting approval. Request approval again."
        }
    }
}

/// Stop/account changes fence the synchronous atomic save itself, not just the
/// async call before it. Receipts distinguish a saved write from bookkeeping failure.
public final class AgentWorkflowWriteLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var receipts: [(AgentWorkflowWrite, AgentWorkflow)] = []
    private let parent: AgentWorkflowWriteLifetime?
    private let executionLease: AgentWorkflowExecutionScope.Lease?
    public init(parent: AgentWorkflowWriteLifetime? = nil, executionLease: AgentWorkflowExecutionScope.Lease? = nil) {
        self.parent = parent; self.executionLease = executionLease
    }
    public func close() { lock.withLock { active = false } }
    public func check() throws {
        try combinedExecutionLease()?.check()
        try withActive { }
    }
    public func committed(for change: AgentWorkflowWrite) -> AgentWorkflow? {
        lock.withLock { receipts.last(where: { $0.0 == change })?.1 }
    }
    private func combinedExecutionLease() throws -> AgentWorkflowExecutionScope.Lease? {
        let ancestor = try parent?.combinedExecutionLease()
        guard let executionLease else { return ancestor }
        return try ancestor.map { try $0.inheriting(executionLease) } ?? executionLease
    }
    private func withActive<Value>(_ operation: () throws -> Value) throws -> Value {
        func own() throws -> Value {
            try lock.withLock {
                guard active else { throw CancellationError() }
                try Task.checkCancellation()
                return try operation()
            }
        }
        if let parent { return try parent.withActive { try own() } }
        return try own()
    }
    func commit(_ change: AgentWorkflowWrite, operation: () throws -> AgentWorkflow) throws -> AgentWorkflow {
        let executionLease = try combinedExecutionLease()
        return try withActive {
            let saved: AgentWorkflow
            if let executionLease { saved = try executionLease.commit(operation) }
            else { saved = try operation() }
            receipts.append((change, saved))
            return saved
        }
    }
}

/// Deletion reviews one exact definition and the same library revision as writes.
/// It is deliberately separate from a write so approved text cannot imply removal.
public struct AgentWorkflowDeletion: Sendable, Equatable {
    public let requesterID: UUID
    public let expectedRevision: UUID
    public let workflow: AgentWorkflow
    public init(requesterID: UUID, expectedRevision: UUID, workflow: AgentWorkflow) {
        self.requesterID = requesterID; self.expectedRevision = expectedRevision; self.workflow = workflow
    }
}

public enum AgentWorkflowDeletionError: LocalizedError, Equatable, Sendable {
    case invalid, unavailable
    public var errorDescription: String? {
        switch self {
        case .invalid: "Workflow deletion requires only target, action and an exact workflow ID."
        case .unavailable: "Only your own local manual single-prompt workflows within the review limit can be deleted here. Source-linked, managed and other agents' workflows are protected."
        }
    }
}

public final class AgentWorkflowDeletionLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var receipts: [AgentWorkflowDeletion] = []
    private let parent: AgentWorkflowDeletionLifetime?
    private let executionLease: AgentWorkflowExecutionScope.Lease?
    public init(parent: AgentWorkflowDeletionLifetime? = nil, executionLease: AgentWorkflowExecutionScope.Lease? = nil) {
        self.parent = parent; self.executionLease = executionLease
    }
    public func close() { lock.withLock { active = false } }
    public func check() throws {
        try combinedExecutionLease()?.check()
        try withActive { }
    }
    public func committed(_ change: AgentWorkflowDeletion) -> Bool { lock.withLock { receipts.contains(change) } }
    private func combinedExecutionLease() throws -> AgentWorkflowExecutionScope.Lease? {
        let ancestor = try parent?.combinedExecutionLease()
        guard let executionLease else { return ancestor }
        return try ancestor.map { try $0.inheriting(executionLease) } ?? executionLease
    }
    private func withActive<Value>(_ operation: () throws -> Value) throws -> Value {
        func own() throws -> Value {
            try lock.withLock {
                guard active else { throw CancellationError() }
                try Task.checkCancellation()
                return try operation()
            }
        }
        if let parent { return try parent.withActive { try own() } }
        return try own()
    }
    func commit(_ change: AgentWorkflowDeletion, operation: () throws -> Void) throws {
        let executionLease = try combinedExecutionLease()
        try withActive {
            if let executionLease { try executionLease.commit(operation) }
            else { try operation() }
            receipts.append(change)
        }
    }
}
