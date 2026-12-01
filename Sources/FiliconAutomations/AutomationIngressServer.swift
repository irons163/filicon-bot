import Foundation
import Network
import Darwin
import CryptoKit
import FiliconAccount
import OSLog

/// A per-delivery process lock is held across the asynchronous sink handoff.
/// It is released automatically on process exit and never unlinked while live.
private final class IngressNonceLease {
    private let fd: Int32
    init(stateURL: URL, key: String) throws {
        let parent = stateURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AutomationIngressError.persistence("Unable to access ingress lock directory.") }
        defer { close(directory) }
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        // Bounded stripes avoid creating an unbounded number of lock files.
        let name = ".\(stateURL.lastPathComponent).nonce-\(hash.prefix(2)).lock"
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        var descriptor: Int32 = -1
        while descriptor < 0 {
            descriptor = openat(directory, name, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if descriptor >= 0 { break }
            guard errno == ENOENT || errno == EINTR, DispatchTime.now().uptimeNanoseconds < deadline else {
                throw AutomationIngressError.persistence("Unable to open ingress nonce lock.")
            }
            usleep(1_000)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              fchmod(descriptor, mode_t(0o600)) == 0 else {
            close(descriptor); throw AutomationIngressError.persistence("Unsafe ingress nonce lock.")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno; close(descriptor)
            if error == EWOULDBLOCK || error == EAGAIN { throw AutomationIngressError.busy }
            throw AutomationIngressError.persistence("Unable to lock ingress nonce.")
        }
        fd = descriptor
    }
    deinit { _ = flock(fd, LOCK_UN); close(fd) }
}

/// Owns a kernel lock until a credential-creation attempt has finished.
/// It carries no secret and cannot be constructed by an event or model payload.
public final class AutomationIngressCreationLease: @unchecked Sendable {
    fileprivate let process: AutomationProcessLease
    fileprivate let route: AutomationIngressRoute
    fileprivate let storePath: String
    fileprivate init(process: AutomationProcessLease, route: AutomationIngressRoute, storeURL: URL) {
        self.process = process; self.route = route
        // Standardizing a file URL can change its spelling once the state file exists.
        self.storePath = storeURL.path
    }
}

private struct PendingIngressCreation: Codable, Sendable {
    let ownerID: UUID
    let route: AutomationIngressRoute
    let expectedVersion: UUID?
}

fileprivate struct AutomationIngressPersistentState: Codable, Sendable {
    struct SlackAcknowledgement: Codable, Sendable {
        let routeVersion: UUID?
    }

    var routes: [AutomationIngressRoute] = []
    var bindMode: AutomationIngressBindMode = .loopback
    var requestedPort: UInt16 = 0
    var shouldRun = false
    var usedNonces: [String: Date] = [:]
    // Older nonce reservations do not prove that handoff finished.
    var acknowledgedSlackCallbacks: [String: SlackAcknowledgement]? = nil
    var routeVersions: [String: UUID]? = nil
    // Retired references are never reused: cleanup may be retried after a
    // crash without deleting credentials of a newly created route.
    var retiredSecretReferences: Set<String>? = nil
    var pendingSecretDeletions: Set<String>? = nil
    var pendingRouteCreations: [String: PendingIngressCreation]? = nil

    func nonceRetentionWindow(_ key: String, replayWindow: TimeInterval) -> TimeInterval {
        // Slack's final standard retry can arrive after the signature freshness window.
        acknowledgedSlackCallbacks?[key] == nil ? replayWindow : max(replayWindow, 600)
    }

    mutating func pruneNonces(at now: Date, window: TimeInterval, retaining pending: Set<String> = []) {
        usedNonces = usedNonces.filter {
            now.timeIntervalSince($0.value) <= nonceRetentionWindow($0.key, replayWindow: window) || pending.contains($0.key)
        }
        acknowledgedSlackCallbacks = acknowledgedSlackCallbacks?.filter { usedNonces[$0.key] != nil }
    }
}

/// An ephemeral proof of one verified ingress handoff. Event JSON cannot
/// construct or serialize it, and it expires when the sink returns.
public final class AutomationIngressAdmission: @unchecked Sendable {
    fileprivate let authority: AutomationIngressAuthority
    fileprivate let event: AutomationEvent
    fileprivate let route: AutomationIngressRoute
    fileprivate let version: UUID?
    fileprivate let generation: UInt64
    fileprivate var active = true // protected by authority.lock

    /// These are metadata only; authority comes from commit, not from copying
    /// the values into an event or a durable record.
    public var provider: AutomationIngressProvider { route.provider }
    public var routeID: UUID { route.id }
    public var routeVersion: UUID? { version }

    fileprivate init(authority: AutomationIngressAuthority, event: AutomationEvent,
                     route: AutomationIngressRoute, version: UUID?, generation: UInt64) {
        self.authority = authority; self.event = event; self.route = route
        self.version = version; self.generation = generation
    }
}

/// An accepted route snapshot. It carries no user identity and remains valid
/// only while the original route and its durable version still exist.
struct AutomationIngressRouteBinding: Codable, Hashable, Sendable {
    let route: AutomationIngressRoute
    let version: UUID?
}

/// Comparison metadata from a verified route, not proof of event admission or
/// user identity. Restore it only from a trusted durable event receipt.
public struct AutomationIngressRecoveryIdentity: Codable, Equatable, Sendable {
    fileprivate let version: UInt8
    fileprivate let routeID: UUID
    fileprivate let routeVersion: UUID
    fileprivate let routeDigest: String
    fileprivate let eventDigest: String
    fileprivate let receiptKey: String
    fileprivate let receiptContent: String
    fileprivate let teams: AutomationTeamsRecoveryIdentity?

    public var requiresTeamsIdentity: Bool { teams != nil }

    fileprivate init(routeID: UUID, routeVersion: UUID, routeDigest: String, eventDigest: String,
                     receiptKey: String, receiptContent: String, teams: AutomationTeamsRecoveryIdentity?) {
        self.version = teams == nil ? 2 : 3; self.routeID = routeID; self.routeVersion = routeVersion
        self.routeDigest = routeDigest; self.eventDigest = eventDigest
        self.receiptKey = receiptKey; self.receiptContent = receiptContent
        self.teams = teams
    }
}

public final class AutomationIngressRouteLease: @unchecked Sendable {
    let authority: AutomationIngressAuthority
    let binding: AutomationIngressRouteBinding
    let event: AutomationEvent
    public var isTeamsRoute: Bool { binding.route.provider == .microsoftTeams }
    fileprivate init(authority: AutomationIngressAuthority, binding: AutomationIngressRouteBinding, event: AutomationEvent) {
        self.authority = authority; self.binding = binding; self.event = event
    }

    public func commit(event: AutomationEvent, operation: () throws -> Void) throws {
        guard self.event == event else { throw AutomationIngressError.invalidRoute }
        try authority.commitBindings([binding], operation: operation)
    }

    /// Called while accepting the exact event. Persist the returned identity in
    /// the same fenced transaction as the receipt; it contains no route secret
    /// reference or event body. Old unversioned routes cannot be recovered.
    public func recoveryIdentity(event: AutomationEvent, teamsAuthorization: AutomationTeamsEventAuthorization? = nil)
        throws -> AutomationIngressRecoveryIdentity {
        guard self.event == event, let version = binding.version else { throw AutomationIngressError.invalidRoute }
        var token: AutomationIngressRecoveryIdentity?
        try commit(event: event) {
            let teams: AutomationTeamsRecoveryIdentity?
            if let teamsAuthorization {
                guard isTeamsRoute, teamsAuthorization.authority === authority, teamsAuthorization.event == event else {
                    throw MicrosoftTeamsIdentityError.authorizationRejected
                }
                teams = try teamsAuthorization.recoveryIdentity()
            } else { teams = nil }
            token = try .init(routeID: binding.route.id, routeVersion: version,
                              routeDigest: AutomationIngressAuthority.recoveryDigest(binding.route),
                              eventDigest: AutomationIngressAuthority.recoveryDigest(event),
                              receiptKey: AutomationIngressAuthority.recoveryDigest(AutomationIngressAuthority.EventKey(connector: event.connectorID, externalID: event.externalEventID)),
                              receiptContent: AutomationIngressAuthority.recoveryDigest(AutomationIngressAuthority.EventContent(kind: event.kind, payload: event.payloadJSON)),
                              teams: teams)
        }
        guard let token else { throw AutomationIngressError.invalidRoute }
        return token
    }
}

/// Host-owned authority for fencing durable admission against route changes.
/// It attests only to the signed ingress handoff, not to a user's identity.
public final class AutomationIngressAuthority: @unchecked Sendable {
    fileprivate let lock = NSLock()
    private let stateURL: URL
    private var generation: UInt64 = 0
    fileprivate init(stateURL: URL) { self.stateURL = stateURL }

    fileprivate func issue(event: AutomationEvent, route: AutomationIngressRoute, version: UUID?) -> AutomationIngressAdmission {
        lock.lock(); defer { lock.unlock() }
        return .init(authority: self, event: event, route: route, version: version, generation: generation)
    }
    fileprivate func finish(_ admission: AutomationIngressAdmission) {
        lock.lock(); admission.active = false; lock.unlock()
    }
    fileprivate func revoke() { lock.lock(); generation &+= 1; lock.unlock() }

    /// Runs a synchronous durable handoff while the attestation is live and
    /// the exact enabled route version is locked against concurrent changes.
    public func commit(_ admission: AutomationIngressAdmission, event: AutomationEvent,
                       operation: () throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        guard admission.authority === self, admission.active, admission.generation == generation,
              admission.event == event else { throw AutomationIngressError.invalidRoute }
        try AutomationService.withStoreLock(stateURL) {
            let state = try AutomationIngressController.loadState(stateURL)
            guard state.routeVersions?[admission.route.id.uuidString] == admission.version,
                  admission.route.enabled, state.routes.contains(admission.route) else {
                throw AutomationIngressError.invalidRoute
            }
            try operation()
        }
    }

    /// Capture a route fence while the original verified handoff is still live.
    /// Unlike the handoff proof, this fence can outlive the sink; every later
    /// use rechecks the durable route under the same lock as route mutations.
    public func retainRoute(_ admission: AutomationIngressAdmission, event: AutomationEvent) throws -> AutomationIngressRouteLease {
        var result: AutomationIngressRouteLease?
        try commit(admission, event: event) {
            result = .init(authority: self, binding: .init(route: admission.route, version: admission.version), event: event)
        }
        guard let result else { throw AutomationIngressError.invalidRoute }
        return result
    }

    // Matches WorkflowService's existing durable event identity; keep these
    // names and JSON field encodings stable for old deduplication receipts.
    fileprivate struct EventKey: Encodable { let connector: UUID; let externalID: String }
    fileprivate struct EventContent: Encodable { let kind: String; let payload: Data }
    fileprivate static func recoveryDigest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    /// Rechecks the original enabled route under its store lock. The caller
    /// must independently validate its trusted receipt, account, definition,
    /// persona, session and any Teams identity before performing an action.
    public func commitRecoveredRoute(_ token: AutomationIngressRecoveryIdentity, event: AutomationEvent,
                                     operation: () throws -> Void) throws {
        guard try Self.recoveryDigest(event) == token.eventDigest else { throw AutomationIngressError.invalidRoute }
        try commitRecoveredRoute(token, trustedReceiptKey: token.receiptKey,
                                 trustedReceiptContent: token.receiptContent, operation: operation)
    }

    /// These digests must be read from the same trusted, validated durable
    /// receipt that stored the token. Teams also requires the exact original
    /// Graph-verified lease and the independently authenticated Filicon account.
    public func commitRecoveredRoute(_ token: AutomationIngressRecoveryIdentity,
                                     trustedReceiptKey: String, trustedReceiptContent: String,
                                     accountID: String? = nil, teamsLease: MicrosoftTeamsIdentityLease? = nil,
                                     operation: () throws -> Void) throws {
        guard token.version == (token.teams == nil ? 2 : 3), token.receiptKey == trustedReceiptKey,
              token.receiptContent == trustedReceiptContent else { throw AutomationIngressError.invalidRoute }
        lock.lock(); defer { lock.unlock() }
        try AutomationService.withStoreLock(stateURL) {
            let state = try AutomationIngressController.loadState(stateURL)
            let matches = state.routes.filter { $0.id == token.routeID }
            guard matches.count == 1, let route = matches.first, route.enabled,
                  state.routeVersions?[route.id.uuidString] == token.routeVersion,
                  try Self.recoveryDigest(route) == token.routeDigest else { throw AutomationIngressError.invalidRoute }
            if route.provider == .microsoftTeams {
                guard let teams = token.teams else { throw AutomationIngressError.invalidRoute }
                guard let accountID, let teamsLease else { throw MicrosoftTeamsIdentityError.authorizationRejected }
                return try teams.commit(accountID: accountID, lease: teamsLease, operation: operation)
            }
            guard token.teams == nil else { throw AutomationIngressError.invalidRoute }
            try operation()
        }
    }

    func commitBindings(_ bindings: [AutomationIngressRouteBinding], operation: () throws -> Void) throws {
        guard !bindings.isEmpty else { return try operation() }
        lock.lock(); defer { lock.unlock() }
        try AutomationService.withStoreLock(stateURL) {
            let state = try AutomationIngressController.loadState(stateURL)
            guard bindings.allSatisfy({ binding in
                binding.route.enabled && state.routes.contains(binding.route)
                    && state.routeVersions?[binding.route.id.uuidString] == binding.version
            }) else { throw AutomationIngressError.invalidRoute }
            try operation()
        }
    }
}

struct AutomationHTTPResponse: Sendable {
    let status: Int
    let reason: String
    let body: Data
    init(_ status: Int, _ reason: String, json: String) {
        self.init(status, reason, jsonBody: Data(json.utf8))
    }
    init(_ status: Int, _ reason: String, jsonBody: Data) {
        self.status = status; self.reason = reason; self.body = jsonBody
    }
    static let slackAcknowledgement = Self(200, "OK", json: #"{"accepted":true}"#)
    var encoded: Data {
        var data = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        data.append(body); return data
    }
}

public actor AutomationIngressController {
    /// True means retained (including an already queued copy). Return false only
    /// when the event was not retained or delivered: the sender may then retry.
    public typealias EventSink = @Sendable (AutomationEvent) async -> Bool
    public typealias VerifiedEventSink = @Sendable (AutomationEvent, AutomationIngressAdmission) async -> Bool
    public static let maximumAuditEntries = 1_000
    private static let logger = Logger(subsystem: "com.filicon.app", category: "AutomationIngress")

    private let stateURL: URL
    private let auditURL: URL
    private let secrets: any AutomationIngressSecretProvider
    private let sink: VerifiedEventSink
    public nonisolated let admissionAuthority: AutomationIngressAuthority
    private let idempotentDurableSink: Bool
    private let limits: AutomationIngressLimits
    private let now: @Sendable () -> Date
    private var persistent: AutomationIngressPersistentState
    private var auditEntries: [AutomationIngressAuditEntry]
    private var listener: NWListener?
    private var connections: IngressConnectionPool?
    private var runtime = AutomationIngressStatus()
    private var activeRequests = 0
    private var rateBuckets: [UUID: [Date]] = [:]
    private var routeRevisions: [UUID: UInt64] = [:]
    private var observedRouteVersions: [String: UUID] = [:]
    private var listenerGeneration: UInt64 = 0
    private var pendingNonces: Set<String> = []
    private let queue = DispatchQueue(label: "com.filicon.automations.ingress", qos: .utility)

    public init(stateURL: URL, auditURL: URL, secrets: any AutomationIngressSecretProvider,
                limits: AutomationIngressLimits = .init(), now: @escaping @Sendable () -> Date = { Date() },
                idempotentDurableSink: Bool = false,
                sink: @escaping EventSink) throws {
        try self.init(stateURL: stateURL, auditURL: auditURL, secrets: secrets, limits: limits, now: now,
                      idempotentDurableSink: idempotentDurableSink,
                      verifiedSink: { event, _ in await sink(event) })
    }

    public init(stateURL: URL, auditURL: URL, secrets: any AutomationIngressSecretProvider,
                limits: AutomationIngressLimits = .init(), now: @escaping @Sendable () -> Date = { Date() },
                idempotentDurableSink: Bool = false,
                verifiedSink: @escaping VerifiedEventSink) throws {
        self.stateURL = stateURL; self.auditURL = auditURL; self.secrets = secrets
        self.admissionAuthority = AutomationIngressAuthority(stateURL: stateURL)
        self.limits = limits; self.now = now; self.sink = verifiedSink; self.idempotentDurableSink = idempotentDurableSink
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        if FileManager.default.fileExists(atPath: stateURL.path) {
            persistent = try decoder.decode(AutomationIngressPersistentState.self, from: Data(contentsOf: stateURL))
        } else { persistent = .init() }
        observedRouteVersions = persistent.routeVersions ?? [:]
        auditEntries = []
        if FileManager.default.fileExists(atPath: auditURL.path) {
            do {
                auditEntries = try decoder.decode([AutomationIngressAuditEntry].self, from: Data(contentsOf: auditURL))
            } catch {
                Self.logger.error("Webhook audit could not be loaded. Route and replay state remain available.")
            }
        }
        runtime.bindMode = persistent.bindMode
        persistent.pruneNonces(at: now(), window: limits.replayWindow)
    }

    deinit {
        listener?.cancel()
        connections?.close()
    }

    public func routes() -> [AutomationIngressRoute] { persistent.routes }
    public func routeSnapshots() throws -> [AutomationIngressRouteSnapshot] {
        try refreshState()
        observedRouteVersions = persistent.routeVersions ?? [:]
        return persistent.routes.map { .init(route: $0, version: persistent.routeVersions?[$0.id.uuidString]) }
    }
    public func audits(limit: Int = 100) -> [AutomationIngressAuditEntry] {
        Array(auditEntries.suffix(max(0, min(limit, Self.maximumAuditEntries))).reversed())
    }
    public func status() -> AutomationIngressStatus { runtime }
    public func shouldRestoreRunningState() -> Bool { persistent.shouldRun }

    @discardableResult
    public func saveRoute(_ proposed: AutomationIngressRoute) throws -> AutomationIngressRoute {
        guard !proposed.name.isEmpty, !proposed.secretReference.isEmpty,
              proposed.secretReference.count <= 300 else { throw AutomationIngressError.invalidRoute }
        let key = proposed.id.uuidString, expected = observedRouteVersions[proposed.id.uuidString]
        try mutateState { state in
            guard state.routeVersions?[key] == expected,
                  !state.routes.contains(where: { $0.id == proposed.id }),
                  !(state.pendingRouteCreations ?? [:]).values.contains(where: { $0.route.id == proposed.id || $0.route.secretReference == proposed.secretReference })
            else { throw AutomationIngressError.staleRoute }
            guard !(state.retiredSecretReferences ?? []).contains(proposed.secretReference) else { throw AutomationIngressError.retiredSecret }
            state.routes.append(proposed)
            var versions = state.routeVersions ?? [:]; versions[key] = UUID(); state.routeVersions = versions
        }
        observedRouteVersions[key] = persistent.routeVersions?[key]
        routeRevisions[proposed.id, default: 0] &+= 1
        return proposed
    }

    @discardableResult
    public func replaceRoute(_ proposed: AutomationIngressRoute, expecting snapshot: AutomationIngressRouteSnapshot) throws -> AutomationIngressRoute {
        guard !proposed.name.isEmpty, !proposed.secretReference.isEmpty, proposed.secretReference.count <= 300,
              proposed.id == snapshot.route.id else { throw AutomationIngressError.invalidRoute }
        let key = proposed.id.uuidString
        try mutateState { state in
            guard state.routeVersions?[key] == snapshot.version,
                  let index = state.routes.firstIndex(where: { $0.id == proposed.id }),
                  state.routes[index] == snapshot.route else { throw AutomationIngressError.staleRoute }
            guard !(state.pendingRouteCreations ?? [:]).values.contains(where: { $0.route.secretReference == proposed.secretReference }) else { throw AutomationIngressError.staleRoute }
            guard !(state.retiredSecretReferences ?? []).contains(proposed.secretReference) else { throw AutomationIngressError.retiredSecret }
            state.routes[index] = proposed
            var versions = state.routeVersions ?? [:]; versions[key] = UUID(); state.routeVersions = versions
        }
        observedRouteVersions[key] = persistent.routeVersions?[key]
        routeRevisions[proposed.id, default: 0] &+= 1
        return proposed
    }

    public func removeRoute(id: UUID) throws {
        _ = try removeRoute(id: id, version: observedRouteVersions[id.uuidString], expectedRoute: nil, retireSecret: false)
    }

    public func removeRoute(_ snapshot: AutomationIngressRouteSnapshot) throws {
        _ = try removeRoute(id: snapshot.route.id, version: snapshot.version, expectedRoute: snapshot.route, retireSecret: false)
    }

    /// Atomically retire an unshared credential with its route. Other routes
    /// already using the reference retain it; the last such removal retires it.
    public func removeRouteAndRetireSecret(_ snapshot: AutomationIngressRouteSnapshot) throws {
        _ = try removeRoute(id: snapshot.route.id, version: snapshot.version, expectedRoute: snapshot.route, retireSecret: true)
    }

    private func removeRoute(id: UUID, version: UUID?, expectedRoute: AutomationIngressRoute?, retireSecret: Bool) throws -> Bool {
        let key = id.uuidString
        var retired = false
        try mutateState { state in
            guard state.routeVersions?[key] == version,
                  let current = state.routes.first(where: { $0.id == id }),
                  expectedRoute.map({ $0 == current }) ?? true else { throw AutomationIngressError.staleRoute }
            state.routes.removeAll { $0.id == id }
            if retireSecret && !state.routes.contains(where: { $0.secretReference == current.secretReference }) {
                var retiredReferences = state.retiredSecretReferences ?? []
                var pending = state.pendingSecretDeletions ?? []
                retiredReferences.insert(current.secretReference); pending.insert(current.secretReference)
                state.retiredSecretReferences = retiredReferences; state.pendingSecretDeletions = pending
                retired = true
            }
            var versions = state.routeVersions ?? [:]; versions[key] = UUID(); state.routeVersions = versions
        }
        observedRouteVersions[key] = persistent.routeVersions?[key]
        routeRevisions[id, default: 0] &+= 1
        rateBuckets[id] = nil
        return retired
    }

    /// Used when Keychain creation succeeded but publishing the route failed.
    /// A reference already in use must never be retired or deleted here.
    public func retireUnreferencedSecret(_ reference: String) throws {
        guard !reference.isEmpty, reference.count <= 300 else { throw AutomationIngressError.invalidRoute }
        try mutateState { state in
            guard !state.routes.contains(where: { $0.secretReference == reference }),
                  !(state.pendingRouteCreations ?? [:]).values.contains(where: { $0.route.secretReference == reference }) else { throw AutomationIngressError.retiredSecret }
            var retired = state.retiredSecretReferences ?? [], pending = state.pendingSecretDeletions ?? []
            retired.insert(reference); pending.insert(reference)
            state.retiredSecretReferences = retired; state.pendingSecretDeletions = pending
        }
    }

    /// Record intent before touching Keychain; the lease protects live attempts
    /// from another instance's abandoned-creation recovery.
    public func beginRouteCreation(_ route: AutomationIngressRoute) throws -> AutomationIngressCreationLease {
        guard !route.name.isEmpty, !route.secretReference.isEmpty, route.secretReference.count <= 300 else { throw AutomationIngressError.invalidRoute }
        let process = try AutomationProcessLease(store: stateURL)
        let lease = AutomationIngressCreationLease(process: process, route: route, storeURL: stateURL)
        let key = route.id.uuidString, expected = observedRouteVersions[key], owner = process.id.uuidString
        try mutateState { state in
            guard (state.pendingRouteCreations ?? [:]).count < 500,
                  state.routeVersions?[key] == expected,
                  !state.routes.contains(where: { $0.id == route.id || $0.secretReference == route.secretReference }),
                  !(state.pendingRouteCreations ?? [:]).values.contains(where: { $0.route.id == route.id || $0.route.secretReference == route.secretReference }) else { throw AutomationIngressError.staleRoute }
            guard !(state.retiredSecretReferences ?? []).contains(route.secretReference) else { throw AutomationIngressError.retiredSecret }
            var pending = state.pendingRouteCreations ?? [:]
            pending[owner] = .init(ownerID: process.id, route: route, expectedVersion: expected)
            state.pendingRouteCreations = pending
        }
        return lease
    }

    @discardableResult
    public func publishCreatedRoute(_ lease: AutomationIngressCreationLease) throws -> AutomationIngressRoute {
        guard lease.storePath == stateURL.path else { throw AutomationIngressError.staleRoute }
        let key = lease.route.id.uuidString, owner = lease.process.id.uuidString
        try mutateState { state in
            guard let pending = state.pendingRouteCreations?[owner], pending.ownerID == lease.process.id,
                  pending.route == lease.route, state.routeVersions?[key] == pending.expectedVersion,
                  !state.routes.contains(where: { $0.id == lease.route.id || $0.secretReference == lease.route.secretReference }),
                  !(state.retiredSecretReferences ?? []).contains(lease.route.secretReference) else { throw AutomationIngressError.staleRoute }
            state.routes.append(lease.route)
            state.pendingRouteCreations?.removeValue(forKey: owner)
            var versions = state.routeVersions ?? [:]; versions[key] = UUID(); state.routeVersions = versions
        }
        observedRouteVersions[key] = persistent.routeVersions?[key]
        routeRevisions[lease.route.id, default: 0] &+= 1
        return lease.route
    }

    public func cancelRouteCreation(_ lease: AutomationIngressCreationLease) throws {
        guard lease.storePath == stateURL.path else { throw AutomationIngressError.staleRoute }
        let owner = lease.process.id.uuidString
        try mutateState { state in
            guard let pending = state.pendingRouteCreations?[owner], pending.ownerID == lease.process.id,
                  pending.route == lease.route,
                  !state.routes.contains(where: { $0.secretReference == pending.route.secretReference }) else { throw AutomationIngressError.staleRoute }
            state.pendingRouteCreations?.removeValue(forKey: owner)
            var retired = state.retiredSecretReferences ?? [], deletions = state.pendingSecretDeletions ?? []
            retired.insert(pending.route.secretReference); deletions.insert(pending.route.secretReference)
            state.retiredSecretReferences = retired; state.pendingSecretDeletions = deletions
        }
    }

    private func recoverAbandonedRouteCreations() throws {
        try refreshState()
        guard !(persistent.pendingRouteCreations ?? [:]).isEmpty else { return }
        try mutateState { state in
            let entries = state.pendingRouteCreations ?? [:]
            let routeIDs = entries.values.map { $0.route.id }
            let references = entries.values.map { $0.route.secretReference }
            guard entries.count <= 500, Set(routeIDs).count == routeIDs.count,
                  Set(references).count == references.count else { throw AutomationIngressError.staleRoute }
            for (key, pending) in entries {
                guard key == pending.ownerID.uuidString, !pending.route.secretReference.isEmpty,
                      pending.route.secretReference.count <= 300,
                      !(state.retiredSecretReferences ?? []).contains(pending.route.secretReference),
                      !(state.pendingSecretDeletions ?? []).contains(pending.route.secretReference),
                      state.routeVersions?[pending.route.id.uuidString] == pending.expectedVersion,
                      !state.routes.contains(where: { $0.id == pending.route.id || $0.secretReference == pending.route.secretReference }) else { throw AutomationIngressError.staleRoute }
                guard try !AutomationProcessLease.isLive(pending.ownerID, store: stateURL) else { continue }
                state.pendingRouteCreations?.removeValue(forKey: key)
                var retired = state.retiredSecretReferences ?? [], deletions = state.pendingSecretDeletions ?? []
                retired.insert(pending.route.secretReference); deletions.insert(pending.route.secretReference)
                state.retiredSecretReferences = retired; state.pendingSecretDeletions = deletions
            }
        }
    }

    /// Cleanup is idempotent. Failed Keychain deletes and crashes leave the
    /// reference pending; no future route can acquire a retired reference.
    public func cleanupRetiredSecrets(using remove: @Sendable (String) async throws -> Void) async throws {
        try recoverAbandonedRouteCreations()
        try refreshState()
        let pending = (persistent.pendingSecretDeletions ?? []).sorted()
        for reference in pending {
            try refreshState()
            guard (persistent.retiredSecretReferences ?? []).contains(reference),
                  !persistent.routes.contains(where: { $0.secretReference == reference }) else {
                throw AutomationIngressError.retiredSecret
            }
            guard (persistent.pendingSecretDeletions ?? []).contains(reference) else { continue }
            try await remove(reference)
            try mutateState { state in
                guard (state.retiredSecretReferences ?? []).contains(reference),
                      !state.routes.contains(where: { $0.secretReference == reference }) else {
                    throw AutomationIngressError.retiredSecret
                }
                state.pendingSecretDeletions?.remove(reference)
            }
        }
    }

    public func start(bindMode: AutomationIngressBindMode = .loopback, port: UInt16 = 0,
                      localNetworkOptIn: Bool = false) throws {
        if bindMode == .localNetwork, !localNetworkOptIn { throw AutomationIngressError.localNetworkRequiresOptIn }
        admissionAuthority.revoke()
        listenerGeneration &+= 1
        let generation = listenerGeneration
        closeListener()
        runtime = .init(state: .starting, bindMode: bindMode)
        let parameters = NWParameters.tcp
        let host = NWEndpoint.Host(bindMode == .loopback ? "127.0.0.1" : "0.0.0.0")
        let requested = NWEndpoint.Port(rawValue: port) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: requested)
        do {
            let newListener = try NWListener(using: parameters)
            let connectionPool = IngressConnectionPool(queue: queue, limits: limits) { [weak self] request in
                guard let self else { return .init(503, "Service Unavailable", json: "{}") }
                return await self.process(request, expectedGeneration: generation)
            }
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { await self?.listenerChanged(state, port: newListener?.port?.rawValue, generation: generation) }
            }
            newListener.newConnectionHandler = { connection in connectionPool.accept(connection) }
            try mutateState { $0.bindMode = bindMode; $0.requestedPort = port; $0.shouldRun = true }
            listener = newListener
            connections = connectionPool
            newListener.start(queue: queue)
        } catch {
            runtime = .init(state: .failed, bindMode: bindMode, error: error.localizedDescription)
            throw AutomationIngressError.network(error.localizedDescription)
        }
    }

    public func stop() throws {
        admissionAuthority.revoke()
        listenerGeneration &+= 1
        closeListener()
        runtime = .init(state: .stopped, bindMode: persistent.bindMode)
        try mutateState { $0.shouldRun = false }
    }

    public func restoreIfNeeded(localNetworkOptIn: Bool) throws {
        guard persistent.shouldRun else { return }
        try start(bindMode: persistent.bindMode, port: persistent.requestedPort,
                  localNetworkOptIn: localNetworkOptIn)
    }

    public func endpointURL(for routeID: UUID) -> URL? {
        guard runtime.state == .running, let port = runtime.port,
              let route = persistent.routes.first(where: { $0.id == routeID }) else { return nil }
        let host = runtime.bindMode == .loopback ? "127.0.0.1" : Self.localHostName
        return URL(string: "http://\(host):\(port)\(route.path)")
    }

    public static var tunnelNotice: String {
        "Filicon does not provide a cloud relay. For public webhooks, explicitly run a trusted HTTPS tunnel to the displayed local endpoint and protect that tunnel separately."
    }

    private static var localHostName: String { ProcessInfo.processInfo.hostName }

    private func closeListener() {
        listener?.cancel()
        listener = nil
        connections?.close()
        connections = nil
    }

    private func listenerChanged(_ state: NWListener.State, port: UInt16?, generation: UInt64) {
        guard generation == listenerGeneration else { return }
        switch state {
        case .ready: runtime = .init(state: .running, bindMode: persistent.bindMode, port: port)
        case .failed(let error):
            admissionAuthority.revoke()
            listenerGeneration &+= 1
            runtime = .init(state: .failed, bindMode: persistent.bindMode, error: error.localizedDescription)
            closeListener()
        case .cancelled where persistent.shouldRun == false: runtime = .init(state: .stopped, bindMode: persistent.bindMode)
        default: break
        }
    }

    func process(_ request: AutomationHTTPRequest, expectedGeneration: UInt64? = nil) async -> AutomationHTTPResponse {
        // Also reject buffered requests from a connection accepted by an old listener.
        if let expectedGeneration, expectedGeneration != listenerGeneration { return response(for: .invalidRoute) }
        guard activeRequests < limits.maximumConcurrentRequests else { return response(for: .busy) }
        activeRequests += 1; defer { activeRequests -= 1 }
        let now = self.now()
        let generation = listenerGeneration
        let routeID = Self.routeID(from: request.path)
        do { try refreshState() } catch { return response(for: .persistence(error.localizedDescription)) }
        let route = routeID.flatMap { id in persistent.routes.first { $0.id == id && $0.enabled } }
        let durableVersion = routeID.flatMap { persistent.routeVersions?[$0.uuidString] }
        let revision = routeID.map { routeRevisions[$0, default: 0] }
        do {
            guard request.method == "POST" else { throw AutomationIngressError.unsupportedMethod }
            guard request.headers["transfer-encoding"] == nil else { throw AutomationIngressError.invalidRequest }
            guard request.headers["content-type"]?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json" else {
                throw AutomationIngressError.unsupportedContentType
            }
            guard let route else { throw AutomationIngressError.invalidRoute }
            _ = try AutomationIngressSignatureVerifier.suppliedSignature(provider: route.provider, request: request)
            let secret: Data
            do { secret = try await secrets.secret(for: route.secretReference) }
            catch { throw AutomationIngressError.missingSecret }
            // Keychain may suspend. Revocation, replacement, or disable/re-enable must
            // invalidate the old admission even if the route's values look identical again.
            try refreshState()
            guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                  persistent.routeVersions?[route.id.uuidString] == durableVersion,
                  persistent.routes.contains(route), route.enabled else { throw AutomationIngressError.invalidRoute }
            guard !secret.isEmpty else { throw AutomationIngressError.missingSecret }
            let admissionTime = self.now()
            let auth = try AutomationIngressSignatureVerifier.verify(provider: route.provider, request: request,
                                                                      secret: secret, now: admissionTime,
                                                                      replayWindow: limits.replayWindow)
            let routeKey = route.id.uuidString.lowercased()
            let bodyKey = "\(routeKey):\(auth.nonce)"
            // Retain compatibility with existing body-keyed reservations and receipts.
            if let duplicate = try replayResponse(for: bodyKey, route: route, version: durableVersion, at: admissionTime) {
                return duplicate
            }
            if route.provider != .slack && route.provider != .microsoftTeams {
                guard allowRate(route.id, now: admissionTime) else { throw AutomationIngressError.rateLimited }
            }
            let delivery = try AutomationIngressEventNormalizer.delivery(route: route, request: request,
                                                                          nonce: auth.nonce, now: admissionTime)
            let nonceKey: String
            switch delivery {
            case let .event(event, true):
                // event_id is covered by the verified signature. Slack uses it
                // to identify the same event across delivery attempts.
                nonceKey = "\(routeKey):slack-event:\(event.externalEventID)"
            case let .event(event, false) where route.provider == .microsoftTeams && event.externalEventID != auth.nonce:
                // Supported Teams activities normalize to a signed, scoped
                // identity that is independent of JSON serialization.
                nonceKey = "\(routeKey):\(event.externalEventID)"
            default:
                nonceKey = bodyKey
            }
            if nonceKey != bodyKey {
                if let duplicate = try replayResponse(for: nonceKey, route: route, version: durableVersion,
                                                      at: admissionTime, slackCallback: route.provider == .slack) {
                    return duplicate
                }
            }
            if route.provider == .slack || route.provider == .microsoftTeams {
                guard allowRate(route.id, now: admissionTime) else { throw AutomationIngressError.rateLimited }
            }
            let event: AutomationEvent
            let slackCallback: Bool
            switch delivery {
            case let .event(normalized, isSlackCallback):
                event = normalized
                slackCallback = isSlackCallback
            case .slackURLVerification(let challenge):
                let body = try JSONEncoder().encode(["challenge": challenge])
                return .init(200, "OK", jsonBody: body)
            case .slackRateLimited:
                try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now,
                                  disposition: .accepted, reason: "Slack event delivery rate limited"))
                return .init(200, "OK", json: "{}")
            }
            let nonceLease = try IngressNonceLease(stateURL: stateURL, key: nonceKey)
            defer { withExtendedLifetime(nonceLease) {} }
            // Another process may have completed this delivery before we obtained the lease.
            try refreshState()
            guard persistent.routeVersions?[route.id.uuidString] == durableVersion,
                  persistent.routes.contains(route) else { throw AutomationIngressError.invalidRoute }
            if let duplicate = try replayResponse(for: nonceKey, route: route, version: durableVersion,
                                                  at: admissionTime, slackCallback: slackCallback) {
                return duplicate
            }
            // Generic sinks may already have irreversible effects, so reserve
            // their nonce first. A host that guarantees a durable idempotent
            // sink instead records the nonce after handoff: a crash before the
            // handoff then permits a safe sender retry, and a crash afterwards
            // is deduplicated by that sink's durable journal.
            if !idempotentDurableSink {
                try mutateState { state in
                    guard state.routeVersions?[route.id.uuidString] == durableVersion, state.routes.contains(route) else { throw AutomationIngressError.invalidRoute }
                    state.pruneNonces(at: admissionTime, window: limits.replayWindow, retaining: pendingNonces)
                    guard state.usedNonces[nonceKey] == nil else { throw AutomationIngressError.replay }
                    state.usedNonces[nonceKey] = admissionTime
                }
            }
            pendingNonces.insert(nonceKey)
            defer { pendingNonces.remove(nonceKey) }
            let admission = admissionAuthority.issue(event: event, route: route, version: durableVersion)
            let queued = await sink(event, admission)
            admissionAuthority.finish(admission)
            if !queued {
                // Only a confirmed rejection is safe to release. Unknown outcomes or
                // failures after acceptance must retain their durable replay marker.
                if !idempotentDurableSink {
                    try mutateState { $0.usedNonces[nonceKey] = nil }
                }
                throw AutomationIngressError.busy
            }
            let completedAt = max(admissionTime, self.now())
            try mutateState { state in
                state.pruneNonces(at: completedAt, window: limits.replayWindow, retaining: pendingNonces)
                state.usedNonces[nonceKey] = completedAt
                if slackCallback {
                    if state.acknowledgedSlackCallbacks == nil { state.acknowledgedSlackCallbacks = [:] }
                    state.acknowledgedSlackCallbacks?[nonceKey] = .init(routeVersion: durableVersion)
                }
            }
            do {
                try record(.init(routeID: route.id, provider: route.provider, receivedAt: now,
                                 disposition: .accepted, reason: "queued", externalEventID: event.externalEventID,
                                 deliveryID: route.provider == .github ? request.githubDeliveryID : nil))
            } catch {
                // Delivery and replay protection already committed.
                Self.logger.error("Accepted webhook audit entry could not be saved.")
            }
            switch route.provider {
            case .microsoftTeams:
                return .init(200, "OK", json: #"{"type":"message","text":"Filicon received your message."}"#)
            case .slack where slackCallback:
                return .slackAcknowledgement
            case .linear:
                return .init(200, "OK", json: #"{"accepted":true}"#)
            default:
                return .init(202, "Accepted", json: #"{"accepted":true}"#)
            }
        } catch let error as AutomationIngressError {
            try? record(.init(routeID: routeID, provider: route?.provider, receivedAt: now,
                              disposition: .rejected, reason: error.localizedDescription))
            return response(for: error)
        } catch {
            try? record(.init(routeID: routeID, provider: route?.provider, receivedAt: now,
                              disposition: .rejected, reason: "invalid JSON payload"))
            return .init(400, "Bad Request", json: #"{"accepted":false,"error":"invalid_request"}"#)
        }
    }

    private func allowRate(_ id: UUID, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-60)
        var bucket = (rateBuckets[id] ?? []).filter { $0 >= cutoff }
        guard bucket.count < limits.requestsPerMinutePerRoute else { rateBuckets[id] = bucket; return false }
        bucket.append(now); rateBuckets[id] = bucket; return true
    }
    private func replayResponse(for nonce: String, route: AutomationIngressRoute, version: UUID?,
                                at time: Date, slackCallback: Bool = false) throws -> AutomationHTTPResponse? {
        if pendingNonces.contains(nonce) {
            throw slackCallback ? AutomationIngressError.busy : AutomationIngressError.replay
        }
        guard let receivedAt = persistent.usedNonces[nonce],
              time.timeIntervalSince(receivedAt) <= persistent.nonceRetentionWindow(nonce, replayWindow: limits.replayWindow)
        else { return nil }
        if route.provider == .slack, let receipt = persistent.acknowledgedSlackCallbacks?[nonce],
           receipt.routeVersion == version {
            return .slackAcknowledgement
        }
        // A Slack reservation written before a non-idempotent handoff may
        // survive a crash. Only a completed receipt produces an acknowledgement.
        if slackCallback, persistent.acknowledgedSlackCallbacks?[nonce] == nil {
            throw AutomationIngressError.busy
        }
        throw AutomationIngressError.replay
    }
    private func record(_ entry: AutomationIngressAuditEntry) throws {
        do {
            auditEntries = try AutomationService.withStoreLock(auditURL) {
                var current: [AutomationIngressAuditEntry] = []
                if let bytes = try AutomationService.storedBytes(auditURL) {
                    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
                    current = try decoder.decode([AutomationIngressAuditEntry].self, from: bytes)
                }
                current.append(entry)
                if current.count > Self.maximumAuditEntries { current.removeFirst(current.count - Self.maximumAuditEntries) }
                try Self.write(current, to: auditURL)
                return current
            }
        } catch {
            throw AutomationIngressError.persistence("Unable to persist webhook audit log: \(error.localizedDescription)")
        }
    }
    fileprivate static func loadState(_ url: URL) throws -> AutomationIngressPersistentState {
        guard let bytes = try AutomationService.storedBytes(url) else { return .init() }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(AutomationIngressPersistentState.self, from: bytes)
    }
    private func refreshState() throws {
        do { persistent = try AutomationService.withStoreLock(stateURL) { try Self.loadState(stateURL) } }
        catch { throw AutomationIngressError.persistence(error.localizedDescription) }
    }
    private func mutateState(_ change: (inout AutomationIngressPersistentState) throws -> Void) throws {
        do {
            persistent = try AutomationService.withStoreLock(stateURL) {
                var candidate = try Self.loadState(stateURL)
                try change(&candidate)
                try Self.write(candidate, to: stateURL)
                return candidate
            }
        } catch let error as AutomationIngressError { throw error }
        catch { throw AutomationIngressError.persistence(error.localizedDescription) }
    }
    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: [.atomic])
    }
    private static func routeID(from path: String) -> UUID? {
        guard path.hasPrefix("/hooks/"), !path.contains("?"), !path.contains("#") else { return nil }
        let raw = String(path.dropFirst("/hooks/".count))
        guard !raw.contains("/"), raw == raw.lowercased() else { return nil }
        return UUID(uuidString: raw)
    }
    private func response(for error: AutomationIngressError) -> AutomationHTTPResponse {
        switch error {
        case .unsupportedMethod: .init(405, "Method Not Allowed", json: #"{"accepted":false,"error":"method"}"#)
        case .unsupportedContentType: .init(415, "Unsupported Media Type", json: #"{"accepted":false,"error":"content_type"}"#)
        case .bodyTooLarge: .init(413, "Content Too Large", json: #"{"accepted":false,"error":"too_large"}"#)
        case .unauthorized, .staleRequest, .replay, .missingSecret: .init(401, "Unauthorized", json: #"{"accepted":false,"error":"unauthorized"}"#)
        case .rateLimited: .init(429, "Too Many Requests", json: #"{"accepted":false,"error":"rate_limited"}"#)
        case .busy: .init(503, "Service Unavailable", json: #"{"accepted":false,"error":"busy"}"#)
        case .invalidRoute, .staleRoute, .retiredSecret: .init(404, "Not Found", json: #"{"accepted":false,"error":"not_found"}"#)
        case .persistence, .network: .init(500, "Internal Server Error", json: #"{"accepted":false,"error":"internal"}"#)
        default: .init(400, "Bad Request", json: #"{"accepted":false,"error":"invalid_request"}"#)
        }
    }
}

// Listener and connection callbacks share one serial queue. The controller
// may retire the pool from its actor without waiting on that queue.
final class IngressConnectionPool: @unchecked Sendable {
    private let queue: DispatchQueue
    private let limits: AutomationIngressLimits
    private let lifetime: DispatchTimeInterval
    private let handler: @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse
    private var readers: [UUID: ConnectionReader] = [:]
    private var closed = false

    init(queue: DispatchQueue, limits: AutomationIngressLimits, lifetime: DispatchTimeInterval = .seconds(15),
         handler: @escaping @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse) {
        self.queue = queue
        self.limits = limits
        self.lifetime = lifetime
        self.handler = handler
    }

    func accept(_ connection: NWConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !closed, readers.count < limits.maximumConcurrentRequests else {
            connection.cancel()
            return
        }
        let id = UUID()
        let reader = ConnectionReader(connection: connection, limits: limits, queue: queue, handler: handler) { [weak self] in
            self?.readers.removeValue(forKey: id)
        }
        readers[id] = reader
        reader.start(lifetime: lifetime)
    }

    func close() {
        queue.async { [self] in
            closed = true
            for reader in Array(readers.values) { reader.close() }
        }
    }
}

private final class ConnectionReader: @unchecked Sendable {
    private let connection: NWConnection
    private let limits: AutomationIngressLimits
    private let queue: DispatchQueue
    private let handler: @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse
    private let onClose: @Sendable () -> Void
    private var buffer = Data()
    private var deadline: DispatchWorkItem?
    private var closed = false

    init(connection: NWConnection, limits: AutomationIngressLimits, queue: DispatchQueue,
         handler: @escaping @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse,
         onClose: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.limits = limits
        self.queue = queue
        self.handler = handler
        self.onClose = onClose
    }

    func start(lifetime: DispatchTimeInterval) {
        let timeout = DispatchWorkItem { [weak self] in self?.close() }
        deadline = timeout
        queue.asyncAfter(deadline: .now() + lifetime, execute: timeout)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.receive()
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func close() {
        guard !closed else { return }
        closed = true
        deadline?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose()
    }

    private func receive() {
        guard !closed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            if let data { self.buffer.append(data) }
            switch AutomationHTTPRequestParser.parse(self.buffer, limits: self.limits) {
            case .complete(let request):
                Task { [weak self, handler = self.handler, queue = self.queue] in
                    let response = await handler(request)
                    queue.async { [weak self] in self?.finish(response) }
                }
            case .rejected(let error):
                let response = error == .bodyTooLarge
                    ? AutomationHTTPResponse(413, "Content Too Large", json: #"{"accepted":false,"error":"too_large"}"#)
                    : AutomationHTTPResponse(400, "Bad Request", json: #"{"accepted":false,"error":"invalid_request"}"#)
                self.finish(response)
            case .incomplete:
                if complete || error != nil { self.close() }
                else { self.receive() }
            }
        }
    }
    private func finish(_ response: AutomationHTTPResponse) {
        guard !closed else { return }
        connection.send(content: response.encoded, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }
}
