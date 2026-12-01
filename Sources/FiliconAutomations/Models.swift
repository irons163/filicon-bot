import Foundation
import FiliconAccount

public struct AutomationEventTrigger: Codable, Hashable, Sendable {
    public let connectorID: UUID
    public let kind: String
    public let filtersJSON: Data
    public init(connectorID: UUID, kind: String, filtersJSON: Data = Data("{}".utf8)) {
        self.connectorID = connectorID
        self.kind = kind
        self.filtersJSON = filtersJSON
    }
}

public enum AutomationTrigger: Codable, Hashable, Sendable {
    case cron(expression: String, timeZoneIdentifier: String?)
    case event(AutomationEventTrigger)
    case platform(PlatformAutomationTrigger)
    case anyOf([AutomationTrigger])
    case unknown(kind: String, payloadJSON: Data)

    /// Every platform involved, including OR members, for complete disclosure.
    public var platformSources: Set<String> {
        switch self {
        case .platform(let value): [value.platform]
        case .anyOf(let values): values.reduce(into: []) { $0.formUnion($1.platformSources) }
        case .cron, .event, .unknown: []
        }
    }

    public var containsTimeTrigger: Bool {
        switch self {
        case .cron: true
        case .anyOf(let members): members.contains(where: \.containsTimeTrigger)
        case .event, .platform, .unknown: false
        }
    }
}

public struct Automation: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let agentID: UUID
    public var name: String
    public var prompt: String
    public var trigger: AutomationTrigger
    public var enabled: Bool
    public let createdAt: Date
    public var lastRunAt: Date?
    public var nextRunAt: Date?
    public var revision: Int64
    public var guardPaused: Bool
    /// Changes when guard-owned pause authority changes, without changing the
    /// reviewed definition revision or user-visible schedule identity.
    var guardGeneration: UUID? = nil

    static func persistedCreationTime(_ date: Date) -> Date {
        // Match the store's milliseconds-since-1970 codec. A Date read back
        // after another process writes can differ in floating-point precision.
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000) / 1_000)
    }

    func hasSameCreationTime(as other: Automation) -> Bool {
        Self.persistedCreationTime(createdAt) == Self.persistedCreationTime(other.createdAt)
    }

    public init(
        id: UUID = UUID(), agentID: UUID, name: String, prompt: String,
        trigger: AutomationTrigger, enabled: Bool = true,
        createdAt: Date = Date(), lastRunAt: Date? = nil,
        nextRunAt: Date? = nil, revision: Int64 = 1, guardPaused: Bool = false
    ) {
        self.id = id; self.agentID = agentID; self.name = name; self.prompt = prompt
        self.trigger = trigger; self.enabled = enabled; self.createdAt = createdAt
        self.lastRunAt = lastRunAt; self.nextRunAt = nextRunAt
        self.revision = revision; self.guardPaused = guardPaused
    }
}

public enum AutomationRunOrigin: String, Codable, Hashable, Sendable { case schedule, manual, event }
public enum AutomationRunStatus: String, Codable, Hashable, Sendable { case running, ok, error, interrupted, cancelled }

public struct AutomationRun: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let automationID: UUID
    public let trigger: AutomationRunOrigin
    public let startedAt: Date
    public var finishedAt: Date?
    public var status: AutomationRunStatus
    public var detail: String?
    public var coalescedEventIDs: [String]
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var actualCost: Decimal?
    /// Host-owned run lease used only to distinguish live runs from crashes.
    var executionOwnerID: UUID?

    public init(
        id: UUID = UUID(), automationID: UUID, trigger: AutomationRunOrigin,
        startedAt: Date = Date(), finishedAt: Date? = nil,
        status: AutomationRunStatus = .running, detail: String? = nil,
        coalescedEventIDs: [String] = [], inputTokens: Int? = nil,
        outputTokens: Int? = nil, actualCost: Decimal? = nil
    ) {
        self.id = id; self.automationID = automationID; self.trigger = trigger
        self.startedAt = startedAt; self.finishedAt = finishedAt; self.status = status
        self.detail = detail; self.coalescedEventIDs = coalescedEventIDs
        self.inputTokens = inputTokens; self.outputTokens = outputTokens; self.actualCost = actualCost
    }
}

public struct AutomationEvent: Codable, Hashable, Sendable {
    public let connectorID: UUID
    public let kind: String
    public let externalEventID: String
    public let payloadJSON: Data
    public let occurredAt: Date
    public init(connectorID: UUID, kind: String, externalEventID: String, payloadJSON: Data, occurredAt: Date = Date()) {
        self.connectorID = connectorID; self.kind = kind; self.externalEventID = externalEventID
        self.payloadJSON = payloadJSON; self.occurredAt = occurredAt
    }
}

public struct AutomationWake: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let agentID: UUID
    public let runID: UUID
    /// Older stores did not retain this relationship after history trimming.
    public let automationID: UUID?
    public let status: AutomationRunStatus
    public let detail: String
    public let createdAt: Date
    public init(id: UUID = UUID(), agentID: UUID, runID: UUID, status: AutomationRunStatus, detail: String, createdAt: Date = Date(), automationID: UUID? = nil) {
        self.id = id; self.agentID = agentID; self.runID = runID
        self.automationID = automationID
        self.status = status; self.detail = detail; self.createdAt = createdAt
    }
}

public struct ArchivedAutomationRun: Identifiable, Sendable {
    public var id: UUID { run.id }
    public let routineName: String
    public let agentID: UUID
    public let run: AutomationRun
}

public struct AutomationHistorySnapshot: Sendable {
    public let definitions: [Automation]
    public let recentRuns: [UUID: [AutomationRun]]
    public let archivedRuns: [ArchivedAutomationRun]
    public let wakes: [AutomationWake]
}

public struct AutomationExecutionResult: Hashable, Sendable {
    public let detail: String
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let actualCost: Decimal?
    public init(detail: String, inputTokens: Int? = nil, outputTokens: Int? = nil, actualCost: Decimal? = nil) {
        self.detail = detail; self.inputTokens = inputTokens
        self.outputTokens = outputTokens; self.actualCost = actualCost
    }
}

/// Host account and lifecycle fence for a durable event handoff.
public struct AutomationEventScope: Sendable {
    public let accountID: String
    private let fence: AutomationSpendGuardCommitGuard
    private let ingressLease: AutomationIngressRouteLease?
    private let ingressAuthority: AutomationIngressAuthority?
    private let teamsAuthorization: AutomationTeamsEventAuthorization?
    private let teamsIdentityLease: MicrosoftTeamsIdentityLease?
    private let teamsAccountExpiry: Date?
    private let teamsAccountDeadline: ContinuousClock.Instant?
    private let restoreTeams: (@Sendable () async throws -> MicrosoftTeamsIdentityLease?)?
    public init(accountID: String, ingressLease: AutomationIngressRouteLease? = nil,
                ingressAuthority: AutomationIngressAuthority? = nil,
                teamsAuthorization: AutomationTeamsEventAuthorization? = nil,
                teamsIdentityLease: MicrosoftTeamsIdentityLease? = nil,
                teamsAccountExpiry: Date? = nil,
                restoreTeams: (@Sendable () async throws -> MicrosoftTeamsIdentityLease?)? = nil,
                commit: @escaping AutomationSpendGuardCommitGuard = { try $0() }) {
        self.accountID = accountID; self.fence = commit
        self.ingressLease = ingressLease; self.ingressAuthority = ingressAuthority
        self.teamsAuthorization = teamsAuthorization; self.teamsIdentityLease = teamsIdentityLease
        self.teamsAccountExpiry = teamsAccountExpiry
        self.restoreTeams = restoreTeams
        self.teamsAccountDeadline = teamsAccountExpiry.map { expiry in
            let interval = expiry.timeIntervalSinceNow
            return ContinuousClock.now.advanced(by: .seconds(interval.isFinite ? max(0, min(interval, 3_155_760_000)) : 0))
        }
    }
    func commit(_ operation: () throws -> Void) throws { try fence(operation) }
    func source(for event: AutomationEvent) throws -> AutomationIngressRouteBinding? {
        guard let ingressLease else { return nil }
        guard let ingressAuthority, ingressLease.authority === ingressAuthority,
              ingressLease.event == event, ingressLease.binding.route.id == event.connectorID else {
            throw AutomationIngressError.invalidRoute
        }
        return ingressLease.binding
    }
    func isCurrent(_ binding: AutomationIngressRouteBinding) throws -> Bool {
        guard let ingressAuthority else { throw AutomationIngressError.invalidRequest }
        do { try ingressAuthority.commitBindings([binding]) {}; return true }
        catch AutomationIngressError.invalidRoute { return false }
    }
    func commitSources(_ bindings: [AutomationIngressRouteBinding], operation: () throws -> Void) throws {
        guard !bindings.isEmpty else { return try operation() }
        guard let ingressAuthority else { throw AutomationIngressError.invalidRequest }
        try ingressAuthority.commitBindings(bindings, operation: operation)
    }
    func teamsSource(for event: AutomationEvent) throws -> AutomationTeamsRecoveryIdentity? {
        guard let teamsAuthorization else { return nil }
        guard teamsAuthorization.event == event, teamsAuthorization.snapshot.accountID == accountID,
              let ingressAuthority, ingressAuthority === teamsAuthorization.authority,
              let ingressLease, ingressLease.authority === ingressAuthority, ingressLease.event == event,
              ingressLease.binding.route.provider == .microsoftTeams,
              let teamsIdentityLease, teamsIdentityLease === teamsAuthorization.identityLease else {
            throw MicrosoftTeamsIdentityError.authorizationRejected
        }
        try checkTeamsAccountExpiry()
        let proof = try teamsAuthorization.recoveryIdentity(expirationLimit: teamsAccountExpiry)
        let milliseconds = (proof.expiresAt.timeIntervalSince1970 * 1_000).rounded(.down)
        return .init(snapshot: proof.snapshot, expiresAt: Date(timeIntervalSince1970: milliseconds / 1_000))
    }

    /// Resolve a missing lease only when there is restricted work to recover.
    /// The host distinguishes an unavailable check from a revoked login.
    func resolvingTeams() async throws -> AutomationEventScope {
        guard teamsIdentityLease == nil, let restoreTeams else { return self }
        let restored = try await restoreTeams()
        return .init(accountID: accountID, ingressLease: ingressLease, ingressAuthority: ingressAuthority,
                     teamsIdentityLease: restored, teamsAccountExpiry: teamsAccountExpiry, commit: fence)
    }

    func commitTeams(_ authorization: AutomationTeamsRecoveryIdentity?, operation: () throws -> Void) throws {
        guard let authorization else { return try operation() }
        guard let teamsIdentityLease else { throw MicrosoftTeamsIdentityError.superseded }
        try authorization.commit(accountID: accountID, lease: teamsIdentityLease) {
            try checkTeamsAccountExpiry()
            try operation()
        }
    }

    private func checkTeamsAccountExpiry() throws {
        guard teamsAccountExpiry.map({ $0 > Date() }) ?? true,
              teamsAccountDeadline.map({ $0 > ContinuousClock.now }) ?? true else {
            throw MicrosoftTeamsIdentityError.expired
        }
    }
}

public protocol AutomationExecutor: Sendable {
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult
    func spendGuardContext(for automation: Automation) async throws -> AutomationSpendGuardContext
    func eventScope() async throws -> AutomationEventScope
}

/// A host-created fence for work originating from a restricted Teams event.
/// It is never decoded from an event or a routine definition.
public struct AutomationEventExecutionFence: Sendable {
    private let guardCommit: @Sendable (_ operation: () throws -> Void) throws -> Void
    init(_ guardCommit: @escaping @Sendable (_ operation: () throws -> Void) throws -> Void) { self.guardCommit = guardCommit }
    public func commit(_ operation: () throws -> Void) throws { try guardCommit(operation) }
    public func check() throws { try commit {} }
}

extension AutomationExecutor {
    public func spendGuardContext(for automation: Automation) async throws -> AutomationSpendGuardContext { .init() }
    public func eventScope() async throws -> AutomationEventScope { .init(accountID: "local") }
}

/// Host-created after the durable running record is saved. Definitions and
/// external event payloads cannot choose a run ID or claim its origin.
public struct AutomationRunRequest: Sendable {
    public let automation: Automation
    public let run: AutomationRun
    public let prompt: String
    public let events: [AutomationEvent]
    public let reviewedGroupBindingID: UUID?
    public let activityNudge: AutomationSpendGuardNudge?
    public let eventExecutionFence: AutomationEventExecutionFence?

    public init(automation: Automation, run: AutomationRun, prompt: String, events: [AutomationEvent], reviewedGroupBindingID: UUID? = nil,
                activityNudge: AutomationSpendGuardNudge? = nil, eventExecutionFence: AutomationEventExecutionFence? = nil) {
        self.automation = automation; self.run = run; self.prompt = prompt; self.events = events
        self.reviewedGroupBindingID = reviewedGroupBindingID; self.activityNudge = activityNudge
        self.eventExecutionFence = eventExecutionFence
    }

    public func promptWithActivityReminder(timeZone: TimeZone) -> String {
        guard let activityNudge, run.trigger != .manual, reviewedGroupBindingID == nil,
              activityNudge.agentID == automation.agentID else { return prompt }
        return prompt + "\n\n" + activityNudge.reminder(timeZone: timeZone)
    }
}

/// Opt-in refinement, preserving existing text-only executors. Session routing
/// is a host decision, not an authority field on an imported routine.
public protocol AutomationRunExecutor: AutomationExecutor {
    /// Return true only after the check is durably published in its original
    /// canonical chat. A missing host cannot make the model claim it asked.
    func prepareSpendGuardNudge(_ nudge: AutomationSpendGuardNudge) async throws -> Bool
    /// Propagate the event fence through queued work and hold it at each
    /// synchronous side-effect handoff; a check before an await is insufficient.
    func execute(_ request: AutomationRunRequest) async throws -> AutomationExecutionResult
}

extension AutomationRunExecutor {
    public func prepareSpendGuardNudge(_ nudge: AutomationSpendGuardNudge) async throws -> Bool { false }
}

public enum AutomationServiceError: LocalizedError, Equatable, Sendable {
    case invalidDefinition, unknownAutomation(UUID), maximumDefinitions(Int)
    case listenerLimit, unsupportedTrigger(String), duplicateClaim, agentBusy(UUID), concurrentUpdate, storageUnavailable
    public var errorDescription: String? {
        switch self {
        case .invalidDefinition: "Invalid automation definition."
        case .unknownAutomation(let id): "Unknown automation \(id)."
        case .maximumDefinitions(let value): "An agent supports at most \(value) automations."
        case .listenerLimit: "An automation supports at most eight listeners."
        case .unsupportedTrigger(let kind): "Automation trigger \(kind) is unavailable."
        case .duplicateClaim: "This automation firing was already claimed."
        case .concurrentUpdate: "Automation data changed in another process. Please retry."
        case .storageUnavailable: "Automation data is temporarily unavailable. Please retry."
        case .agentBusy(let id): "Agent \(id) already has an active run."
        }
    }
}
