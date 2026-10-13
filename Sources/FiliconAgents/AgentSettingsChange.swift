import Foundation

/// Host-owned visibility override for one exact account/agent/conversation binding.
/// The host must validate the conversation binding before proposing or committing it.
public struct AgentSidebarVisibility: Codable, Sendable, Equatable {
    public let accountID: String
    public let agentID: UUID
    public let conversationID: UUID
    public let hidden: Bool
    public let revision: UUID

    public init(accountID: String, agentID: UUID, conversationID: UUID, hidden: Bool, revision: UUID = UUID()) {
        self.accountID = accountID
        self.agentID = agentID
        self.conversationID = conversationID
        self.hidden = hidden
        self.revision = revision
    }
}

public struct AgentSidebarVisibilityChange: Sendable, Equatable {
    public let proposed: AgentSidebarVisibility
    public let previous: AgentSidebarVisibility?
    /// Effective UI value before the proposal; legacy chats may have no override.
    public let previousHidden: Bool
    public init(proposed: AgentSidebarVisibility, previous: AgentSidebarVisibility?, previousHidden: Bool? = nil) {
        self.proposed = proposed
        self.previous = previous
        self.previousHidden = previousHidden ?? previous?.hidden ?? false
    }
}

/// Notification and optional host-bound visibility changes share one durable save.
public struct AgentSettingsChange: Sendable, Equatable {
    /// Host-created identity for this proposal, including same-value requests.
    /// It is transient and is never supplied through model tool arguments.
    public let proposalID: UUID
    public let agentID: UUID
    public let notifyOnUpdates: Bool
    public let previousValue: Bool
    public let previousRevision: UUID?
    public let visibility: AgentSidebarVisibilityChange?

    public init(agentID: UUID, notifyOnUpdates: Bool, previousValue: Bool, previousRevision: UUID?,
                visibility: AgentSidebarVisibilityChange? = nil, proposalID: UUID = UUID()) {
        self.proposalID = proposalID
        self.agentID = agentID
        self.notifyOnUpdates = notifyOnUpdates
        self.previousValue = previousValue
        self.previousRevision = previousRevision
        self.visibility = visibility
    }
}

public enum AgentSettingsChangeError: String, LocalizedError, Sendable {
    case invalid = "Invalid or unsupported agent settings change. Use only the boolean settings advertised by this session."
    case stale = "Agent settings changed. Reopen the editor or request approval again."
    public var errorDescription: String? { rawValue }
}

/// Stop/account changes revoke a proposal through the final synchronous save.
public final class AgentSettingsChangeLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var committed: [(AgentSettingsChange, AgentProfile)] = []
    public init() {}
    public func close() { lock.withLock { active = false } }
    public func check() throws {
        try lock.withLock { if !active { throw CancellationError() } }
        try Task.checkCancellation()
    }
    public func committedProfile(for change: AgentSettingsChange) -> AgentProfile? {
        lock.withLock { committed.last(where: { $0.0 == change })?.1 }
    }
    func commit(_ change: AgentSettingsChange, operation: () throws -> AgentProfile) throws -> AgentProfile {
        try lock.withLock {
            guard active else { throw CancellationError() }
            try Task.checkCancellation()
            let profile = try operation()
            committed.append((change, profile))
            return profile
        }
    }
}
