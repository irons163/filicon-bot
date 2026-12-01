import CryptoKit
import Foundation
import FiliconAgents
import FiliconVoice

/// Prepares host-owned account/persona and, when needed, destination fences before
/// any human review. No preparation callback may create an external effect.
public struct PreparedWorkflowAction: Sendable {
    public let plan: AgentWorkflowActionReviewPlan
    public let destination: WorkflowActionDestinationFence?
    public init(plan: AgentWorkflowActionReviewPlan, destination: WorkflowActionDestinationFence? = nil) {
        self.plan = plan; self.destination = destination
    }
}

/// Each supported action uses its exact individually reviewed plan.
public actor WorkflowActionDispatcher: AgentWorkflowActionAuthorizing, AgentWorkflowActionHandling {
    public typealias Prepare = @Sendable (AgentWorkflowActionRequest) async throws -> PreparedWorkflowAction
    public typealias Notify = @Sendable (AgentWorkflowActionReviewPlan) async throws -> Void
    public typealias AppendNote = @Sendable (WorkflowActionPendingReview) async throws -> Void
    private struct Key: Hashable { let runID: UUID; let stepIndex: Int }
    private struct Authorized {
        let original: AgentWorkflowActionRequest
        let plan: AgentWorkflowActionReviewPlan
        let expires: Date
    }
    private let coordinator: WorkflowActionReviewCoordinator
    private let drafts: ComposerDraftStore
    private let prepare: Prepare
    private let onChange: @Sendable () async -> Void
    private let onDraftSaved: @Sendable (UUID, String) async -> Void
    private let notify: Notify
    private let appendNote: AppendNote
    private var authorized: [Key: Authorized] = [:]

    public init(coordinator: WorkflowActionReviewCoordinator, drafts: ComposerDraftStore,
                prepare: @escaping Prepare, onChange: @escaping @Sendable () async -> Void = {},
                onDraftSaved: @escaping @Sendable (UUID, String) async -> Void = { _, _ in },
                notify: @escaping Notify = { _ in throw CancellationError() },
                appendNote: @escaping AppendNote = { _ in throw CancellationError() }) {
        self.coordinator = coordinator; self.drafts = drafts; self.prepare = prepare; self.onChange = onChange
        self.onDraftSaved = onDraftSaved
        self.notify = notify
        self.appendNote = appendNote
    }

    public func authorize(_ request: AgentWorkflowActionRequest) async -> Bool {
        var grantedPlan: AgentWorkflowActionReviewPlan?
        do {
            try Task.checkCancellation()
            guard let originalLease = request.executionLease,
                  request.definitionLease != nil else { return false }
            try originalLease.check()
            let key = Key(runID: request.runID, stepIndex: request.stepIndex)
            authorized = authorized.filter { $0.value.expires > Date() }
            guard authorized.count < AgentWorkflowLimits.maximumWorkflows, authorized[key] == nil else { return false }
            let prepared = try await prepare(request)
            try Task.checkCancellation()
            var originalFields = prepared.plan.request
            originalFields.executionLease = request.executionLease
            guard originalFields == request,
                  let enriched = prepared.plan.request.executionLease,
                  try enriched.inheriting(originalLease) == enriched else { return false }
            switch prepared.plan.payload {
            case .draft:
                guard request.action == .createDraft, prepared.destination?.plan == prepared.plan else { return false }
            case .notification:
                guard request.action == .notify, prepared.destination == nil else { return false }
            case .transcriptNote:
                guard request.action == .appendTranscriptNote, prepared.destination?.plan == prepared.plan else { return false }
            }
            try await coordinator.request(prepared.plan, destination: prepared.destination, onChange: onChange)
            grantedPlan = prepared.plan
            try Task.checkCancellation()
            try prepared.plan.checkExecutionLease()
            guard authorized[key] == nil else {
                await coordinator.discardGrant(prepared.plan)
                return false
            }
            authorized[key] = Authorized(original: request, plan: prepared.plan, expires: Date().addingTimeInterval(300))
            return true
        } catch {
            if let grantedPlan { await coordinator.discardGrant(grantedPlan) }
            return false
        }
    }

    public func perform(_ request: AgentWorkflowActionRequest) async throws -> String {
        let key = Key(runID: request.runID, stepIndex: request.stepIndex)
        guard let approved = authorized.removeValue(forKey: key) else { throw AgentWorkflowError.actionDenied(request.action.rawValue) }
        guard approved.original == request, approved.expires > Date() else {
            await coordinator.discardGrant(approved.plan)
            throw AgentWorkflowError.actionDenied(request.action.rawValue)
        }
        let review = try await coordinator.consume(approved.plan)
        try Task.checkCancellation()
        switch review.plan.payload {
        case .draft(let conversationID, let text):
            guard let destination = review.destination else { throw AgentWorkflowError.actionDenied(request.action.rawValue) }
            _ = try await drafts.stagePreservedDraft(ComposerDraft(text: text), id: Self.draftID(for: request),
                for: conversationID, accountID: review.plan.accountID, fence: destination)
            await onDraftSaved(conversationID, review.plan.accountID)
            return "Draft saved for review."
        case .notification:
            guard review.destination == nil else { throw AgentWorkflowError.actionDenied(request.action.rawValue) }
            try await notify(review.plan)
            return "Notification submitted."
        case .transcriptNote:
            guard review.destination != nil else { throw AgentWorkflowError.actionDenied(request.action.rawValue) }
            try await appendNote(review)
            return "Note added to conversation."
        }
    }

    /// The host calls this after suspending its account scope and cancelling
    /// reviews, so no already-approved action survives an account switch.
    public func clearAuthorizations() { authorized.removeAll() }

    private static func draftID(for request: AgentWorkflowActionRequest) -> UUID {
        let bytes = Array(SHA256.hash(data: Data("filicon-workflow-draft:v1:\(request.runID.uuidString):\(request.stepIndex)".utf8)).prefix(16))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
