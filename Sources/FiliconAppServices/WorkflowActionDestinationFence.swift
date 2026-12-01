import Foundation
import FiliconAgents
import FiliconDomain

/// Combines the reviewed action's lifecycle and durable definition with the
/// exact repository-backed conversation owner. The SQLite transaction remains
/// held through the synchronous effect, so another cooperating process cannot
/// rebind, hide, delete, or recreate the target during that effect.
public struct WorkflowActionDestinationFence: SynchronousExecutionFence, Hashable {
    public let plan: AgentWorkflowActionReviewPlan
    private let observation: ConversationUnreadObservation
    private let bindingLease: ConversationBindingLease?
    public var ownerVersion: String? { observation.ownerVersion }
    public var recreationToken: UUID? { bindingLease?.recreationToken }

    public init(plan: AgentWorkflowActionReviewPlan, observation: ConversationUnreadObservation,
                bindingLease: ConversationBindingLease? = nil) throws {
        let conversationID: UUID
        switch plan.payload {
        case .draft(let id, _), .transcriptNote(let id, _): conversationID = id
        case .notification: throw AgentWorkflowActionPayloadError.invalid
        }
        guard let agentID = plan.request.agentID,
              observation.conversationID == conversationID,
              observation.binding.accountID == plan.accountID,
              observation.binding.agentID == agentID,
              observation.legacyHiddenAt == nil else { throw CancellationError() }
        if let bindingLease {
            guard bindingLease.conversationID == conversationID, bindingLease.binding == observation.binding,
                  bindingLease.legacyHiddenAt == nil else { throw CancellationError() }
        }
        if case .transcriptNote = plan.payload, bindingLease == nil { throw CancellationError() }
        self.plan = plan
        self.observation = observation
        self.bindingLease = bindingLease
        try check()
    }

    public func check() throws { try commit {} }

    public func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        try plan.commitFenced {
            if let bindingLease {
                return try bindingLease.withValidBinding { try observation.withDurableReadState { _ in try operation() } }
            }
            return try observation.withDurableReadState { _ in try operation() }
        }
    }

    /// The repository rechecks ownerVersion and recreationToken inside its own
    /// database transaction. Do not hold the observation lock across that
    /// transaction: repository publication already acquires it in order.
    public func commitCanonicalWrite<Value>(_ operation: () throws -> Value) throws -> Value {
        guard let bindingLease, ownerVersion != nil else { throw CancellationError() }
        return try plan.commitFenced { try bindingLease.withValidBinding(operation) }
    }

    /// A caller must explicitly construct a new combined authority; silently
    /// dropping an unknown additional fence would widen the permitted action.
    public func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence {
        throw CancellationError()
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.plan == rhs.plan && lhs.observation === rhs.observation && lhs.bindingLease === rhs.bindingLease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(plan)
        hasher.combine(ObjectIdentifier(observation))
        if let bindingLease { hasher.combine(ObjectIdentifier(bindingLease)) }
    }
}
