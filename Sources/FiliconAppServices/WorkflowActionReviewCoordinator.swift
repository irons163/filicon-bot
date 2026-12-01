import Foundation
import FiliconAgents
import FiliconAutoReview

public struct WorkflowActionPendingReview: Identifiable, Hashable, Sendable {
    public let id: String
    public let plan: AgentWorkflowActionReviewPlan
    /// The exact durable destination captured before review, when applicable.
    public let destination: WorkflowActionDestinationFence?
    public let createdAt: Date
    public let expiresAt: Date
    fileprivate let approval: PendingApproval
}

public enum WorkflowActionReviewError: LocalizedError, Equatable, Sendable {
    case unavailable, duplicate, stale, expired
    public var errorDescription: String? { "The workflow action review is no longer available." }
}

/// An approval is specific to one immutable action plan and is consumed once.
/// The host must still hold the plan's execution fence at the actual write.
public actor WorkflowActionReviewCoordinator {
    private struct Key: Hashable { let runID: UUID; let stepIndex: Int }
    // A broker belongs to one pending action. Completed broker IDs and its
    // agent fences are released with the entry rather than accumulating for
    // every workflow run during a long-lived app session.
    private struct Entry {
        let review: WorkflowActionPendingReview
        let broker: PendingApprovalBroker
        let epoch: UInt64
        var registered: Bool
    }
    private var activeAccountID: String?
    private var entries: [String: Entry] = [:]
    private var grants: [Key: WorkflowActionPendingReview] = [:]
    private var epoch: UInt64 = 0
    private var transitions = 0
    // One scheduled run per workflow may legitimately await review at once.
    private let maximumPending = AgentWorkflowLimits.maximumWorkflows

    public init() {}

    public func pendingReviews() -> [WorkflowActionPendingReview] {
        entries.values.filter(\.registered).map(\.review).sorted {
            $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt
        }
    }

    public func request(_ plan: AgentWorkflowActionReviewPlan, destination: WorkflowActionDestinationFence? = nil,
                        lifetime: TimeInterval = 300,
                        onChange: @escaping @Sendable () async -> Void = {}) async throws {
        try Task.checkCancellation()
        try plan.checkExecutionLease()
        switch plan.payload {
        case .notification: guard destination == nil else { throw WorkflowActionReviewError.stale }
        case .draft, .transcriptNote:
            guard let destination, destination.plan == plan else { throw WorkflowActionReviewError.stale }
            try destination.check()
        }
        guard lifetime.isFinite, lifetime > 0 else { throw WorkflowActionReviewError.unavailable }
        if activeAccountID == nil { activeAccountID = plan.accountID }
        guard transitions == 0, activeAccountID == plan.accountID else { throw WorkflowActionReviewError.stale }
        let requestEpoch = epoch
        let key = Key(runID: plan.request.runID, stepIndex: plan.request.stepIndex)
        grants = grants.filter { $0.value.expiresAt > Date() }
        guard entries.count < maximumPending, grants.count < maximumPending else { throw WorkflowActionReviewError.unavailable }
        guard grants[key] == nil, !entries.values.contains(where: {
            $0.review.plan.request.runID == key.runID && $0.review.plan.request.stepIndex == key.stepIndex
        }) else { throw WorkflowActionReviewError.duplicate }
        let created = Date(), expires = created.addingTimeInterval(min(lifetime, 300))
        let fence = ApprovalFence(accountID: plan.accountID, agentID: "workflow-run:\(plan.request.runID.uuidString)",
                                  runID: plan.request.runID, generation: plan.request.generation)
        let conversationID: UUID
        switch plan.payload {
        case .notification: conversationID = plan.request.runID
        case .draft(let id, _), .transcriptNote(let id, _): conversationID = id
        }
        let action = AutoReviewAction(summary: "Review workflow action", target: .resource(kind: "workflow", identifier: plan.request.workflowID),
            risks: [.externalSideEffect], context: .init(fence: fence, conversationID: conversationID,
                toolCallID: "workflow-action:\(plan.request.stepIndex)", metadata: [:]))
        let approval = PendingApproval(action: action, reason: "The exact workflow action requires human approval.",
                                       createdAt: created, expiresAt: expires)
        let review = WorkflowActionPendingReview(id: approval.id, plan: plan, destination: destination,
                                                 createdAt: created, expiresAt: expires, approval: approval)
        let broker = PendingApprovalBroker(maximumPendingPerAgent: 1)
        entries[review.id] = .init(review: review, broker: broker, epoch: requestEpoch, registered: false)
        defer {
            entries.removeValue(forKey: review.id)
            Task { await onChange() }
        }
        try await broker.waitForApprovalToExecute(approval, onRegistered: { [weak self] _ in
            await self?.registered(review.id, onChange: onChange)
        })
        try Task.checkCancellation()
        try plan.checkExecutionLease()
        try destination?.check()
        guard transitions == 0, epoch == requestEpoch, activeAccountID == plan.accountID else { throw WorkflowActionReviewError.stale }
        guard expires > Date() else { throw WorkflowActionReviewError.expired }
        grants[key] = review
    }

    public func resolve(_ expected: WorkflowActionPendingReview, approve: Bool) async throws {
        guard let entry = entries[expected.id], entry.registered, entry.review == expected,
              transitions == 0, epoch == entry.epoch, activeAccountID == expected.plan.accountID else { throw WorkflowActionReviewError.stale }
        do {
            try expected.plan.checkExecutionLease()
            try expected.destination?.check()
        } catch {
            await entry.broker.cancel(reviewID: expected.id, fence: expected.approval.fence)
            throw error
        }
        guard expected.expiresAt > Date() else { throw WorkflowActionReviewError.expired }
        try await entry.broker.resolve(reviewID: expected.id, resolution: approve ? .approve : .deny, fence: expected.approval.fence)
    }

    @discardableResult
    public func consume(_ plan: AgentWorkflowActionReviewPlan) throws -> WorkflowActionPendingReview {
        let key = Key(runID: plan.request.runID, stepIndex: plan.request.stepIndex)
        guard let review = grants.removeValue(forKey: key), review.plan == plan,
              transitions == 0, activeAccountID == plan.accountID else { throw WorkflowActionReviewError.stale }
        guard review.expiresAt > Date() else { throw WorkflowActionReviewError.expired }
        try plan.checkExecutionLease()
        try review.destination?.check()
        return review
    }

    public func discardGrant(_ plan: AgentWorkflowActionReviewPlan) {
        let key = Key(runID: plan.request.runID, stepIndex: plan.request.stepIndex)
        if grants[key]?.plan == plan { grants.removeValue(forKey: key) }
    }

    public func transitionAccount(to accountID: String, onChange: @escaping @Sendable () async -> Void = {}) async {
        epoch &+= 1
        transitions += 1
        activeAccountID = accountID
        grants.removeAll()
        let oldEntries = Array(entries.values)
        for entry in oldEntries {
            await entry.broker.cancel(reviewID: entry.review.id, fence: entry.review.approval.fence)
        }
        transitions -= 1
        await onChange()
    }

    private func registered(_ id: String, onChange: @escaping @Sendable () async -> Void) async {
        guard var entry = entries[id] else { return }
        guard transitions == 0, epoch == entry.epoch, activeAccountID == entry.review.plan.accountID,
              (try? entry.review.plan.checkExecutionLease()) != nil,
              (entry.review.destination == nil || (try? entry.review.destination?.check()) != nil) else {
            await entry.broker.cancel(reviewID: id, fence: entry.review.approval.fence)
            return
        }
        entry.registered = true; entries[id] = entry
        await onChange()
    }
}
