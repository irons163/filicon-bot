import Foundation
import Network

private struct CIPendingFollowUp: Codable, Sendable {
    let routeID: UUID
    let sha: String
    let createdAt: Date
    var attempts: Int
    // Opaque digest of a verified result, never webhook content or credentials.
    var eventID: String? = nil
}

public enum CIFollowUpDeliveryState: Sendable {
    case missing, retained, consumed
}

private struct AutomationIngressPersistentState: Codable, Sendable {
    var routes: [AutomationIngressRoute] = []
    var bindMode: AutomationIngressBindMode = .loopback
    var requestedPort: UInt16 = 0
    var shouldRun = false
    var usedNonces: [String: Date] = [:]
    // Optional for compatibility with state written before durable follow-ups.
    var ciFollowUps: [CIPendingFollowUp]? = nil
}

struct AutomationHTTPResponse: Sendable {
    let status: Int
    let reason: String
    let body: Data
    init(_ status: Int, _ reason: String, json: String) {
        self.status = status; self.reason = reason; self.body = Data(json.utf8)
    }
    var encoded: Data {
        var data = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
        data.append(body); return data
    }
}

public actor AutomationIngressController {
    /// True means retained (including an already queued copy). Return false only
    /// when the event was not retained or delivered: the sender may then retry.
    public typealias EventSink = @Sendable (AutomationEvent) async -> Bool
    public typealias EventPreflight = @Sendable (AutomationEvent) async -> Bool
    public typealias FollowUpPreflight = @Sendable () async -> Bool
    public typealias FollowUpDeliveryStatus = @Sendable (_ routeID: UUID, _ eventID: String) async -> CIFollowUpDeliveryState
    public static let maximumAuditEntries = 1_000

    private let stateURL: URL
    private let auditURL: URL
    private let secrets: any AutomationIngressSecretProvider
    private let sink: EventSink
    private let preflight: EventPreflight
    private let followUpPreflight: FollowUpPreflight
    private let followUpDeliveryStatus: FollowUpDeliveryStatus?
    private let limits: AutomationIngressLimits
    private let now: @Sendable () -> Date
    private let githubCI: GitHubCIVerifier
    private var persistent: AutomationIngressPersistentState
    private var auditEntries: [AutomationIngressAuditEntry]
    private var listener: NWListener?
    private var runtime = AutomationIngressStatus()
    private var activeRequests = 0
    private var rateBuckets: [UUID: [Date]] = [:]
    private var routeRevisions: [UUID: UInt64] = [:]
    private var listenerGeneration: UInt64 = 0
    private var pendingNonces: Set<String> = []
    private struct CIFollowUpKey: Hashable { let routeID: UUID; let sha: String }
    private struct CIFollowUp { let id: UUID; let task: Task<Void, Never> }
    private enum CIAttemptClaim { case allowed, expired, persistenceFailed }
    private enum CIDeliveryProbe { case missing, waiting, consumed, expired, cancelled }
    private enum CIFollowUpOutcome { case retry, done, retainForRestart }
    private var ciFollowUps: [CIFollowUpKey: CIFollowUp] = [:]
    // Multiple signed deliveries can be awaiting different sink outcomes for
    // the same branch head. A rejection must not remove another admission.
    private var ciAdmissionClaims: [CIFollowUpKey: Set<UUID>] = [:]
    private var ciUnacceptedAdmissions: Set<CIFollowUpKey> = []
    private var ciFollowUpDelay: Duration = .seconds(10)
    private static let maximumCIFollowUps = 16
    private static let maximumCIFollowUpAttempts = 6
    private static let maximumCIFollowUpAge: TimeInterval = 600
    private let queue = DispatchQueue(label: "com.filicon.automations.ingress", qos: .utility)

    public init(stateURL: URL, auditURL: URL, secrets: any AutomationIngressSecretProvider,
                limits: AutomationIngressLimits = .init(), now: @escaping @Sendable () -> Date = { Date() },
                githubCI: GitHubCIVerifier = .init(),
                preflight: @escaping EventPreflight = { _ in true },
                followUpPreflight: @escaping FollowUpPreflight = { true },
                followUpDeliveryStatus: FollowUpDeliveryStatus? = nil,
                sink: @escaping EventSink) throws {
        self.stateURL = stateURL; self.auditURL = auditURL; self.secrets = secrets
        self.limits = limits; self.now = now; self.sink = sink; self.preflight = preflight
        self.followUpPreflight = followUpPreflight; self.followUpDeliveryStatus = followUpDeliveryStatus; self.githubCI = githubCI
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let originalState: Data?
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let bytes = try Data(contentsOf: stateURL)
            originalState = bytes
            persistent = try decoder.decode(AutomationIngressPersistentState.self, from: bytes)
        } else { originalState = nil; persistent = .init() }
        if FileManager.default.fileExists(atPath: auditURL.path) {
            auditEntries = try decoder.decode([AutomationIngressAuditEntry].self, from: Data(contentsOf: auditURL))
        } else { auditEntries = [] }
        let pending = persistent.ciFollowUps ?? []
        guard pending.count <= Self.maximumCIFollowUps,
              pending.allSatisfy({ $0.attempts >= 0 && $0.attempts <= Self.maximumCIFollowUpAttempts
                  && $0.sha.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil
                  && ($0.eventID == nil || ($0.eventID?.utf8.count == 74
                      && $0.eventID?.range(of: #"^github-ci:[a-f0-9]{64}$"#, options: .regularExpression) != nil)) }),
              Set(pending.map { "\($0.routeID.uuidString):\($0.sha)" }).count == pending.count else {
            throw AutomationIngressError.persistence("Invalid pending CI follow-ups")
        }
        var upgraded = false
        for index in persistent.routes.indices {
            if let replacement = try persistent.routes[index].githubCI?.addingMissingAppCheckGuard() {
                persistent.routes[index].githubCI = replacement
                upgraded = true
            }
        }
        if upgraded, let originalState {
            // Do not knowingly overwrite a newer snapshot read by another host.
            // Non-participating processes cannot be made atomic by this check.
            guard try Data(contentsOf: stateURL) == originalState else {
                throw AutomationIngressError.persistence("CI route changed during compatibility upgrade")
            }
            do { try Self.write(persistent, to: stateURL) }
            catch { throw AutomationIngressError.persistence("Unable to persist CI compatibility upgrade") }
        }
        runtime.bindMode = persistent.bindMode
        let timestamp = now()
        persistent.usedNonces = persistent.usedNonces.filter { timestamp.timeIntervalSince($0.value) <= limits.replayWindow }
    }

    deinit { listener?.cancel(); ciFollowUps.values.forEach { $0.task.cancel() } }

    // Tests can exercise delayed work without waiting for real CI intervals.
    func setCIFollowUpDelayForTesting(_ delay: Duration) { ciFollowUpDelay = delay }
    func simulateListenerReadyForTesting() { listenerChanged(.ready, port: runtime.port, generation: listenerGeneration) }

    public func routes() -> [AutomationIngressRoute] { persistent.routes }
    public func audits(limit: Int = 100) -> [AutomationIngressAuditEntry] {
        Array(auditEntries.suffix(max(0, min(limit, Self.maximumAuditEntries))).reversed())
    }
    public func status() -> AutomationIngressStatus { runtime }
    public func shouldRestoreRunningState() -> Bool { persistent.shouldRun }

    @discardableResult
    public func saveRoute(_ proposed: AutomationIngressRoute) throws -> AutomationIngressRoute {
        guard !proposed.name.isEmpty, !proposed.secretReference.isEmpty,
              proposed.secretReference.count <= 300 else { throw AutomationIngressError.invalidRoute }
        if let configuration = proposed.githubCI {
            guard proposed.provider == .github, configuration.tokenReference != proposed.secretReference else {
                throw AutomationIngressError.invalidRoute
            }
            try configuration.validate()
        }
        let previous = persistent.routes, previousFollowUps = persistent.ciFollowUps
        persistent.ciFollowUps?.removeAll { $0.routeID == proposed.id }
        if let index = persistent.routes.firstIndex(where: { $0.id == proposed.id }) { persistent.routes[index] = proposed }
        else { persistent.routes.append(proposed) }
        do { try saveState() }
        catch { persistent.routes = previous; persistent.ciFollowUps = previousFollowUps; throw error }
        routeRevisions[proposed.id, default: 0] &+= 1
        cancelCIFollowUps(routeID: proposed.id)
        return proposed
    }

    public func removeRoute(id: UUID) throws {
        let previous = persistent.routes, previousFollowUps = persistent.ciFollowUps
        persistent.routes.removeAll { $0.id == id }
        persistent.ciFollowUps?.removeAll { $0.routeID == id }
        do { try saveState() }
        catch { persistent.routes = previous; persistent.ciFollowUps = previousFollowUps; throw error }
        routeRevisions[id, default: 0] &+= 1
        cancelCIFollowUps(routeID: id)
        rateBuckets[id] = nil
    }

    public func start(bindMode: AutomationIngressBindMode = .loopback, port: UInt16 = 0,
                      localNetworkOptIn: Bool = false) throws {
        if bindMode == .localNetwork, !localNetworkOptIn { throw AutomationIngressError.localNetworkRequiresOptIn }
        listenerGeneration &+= 1
        cancelCIFollowUps()
        let generation = listenerGeneration
        listener?.cancel(); listener = nil
        runtime = .init(state: .starting, bindMode: bindMode)
        let parameters = NWParameters.tcp
        let host = NWEndpoint.Host(bindMode == .loopback ? "127.0.0.1" : "0.0.0.0")
        let requested = NWEndpoint.Port(rawValue: port) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: requested)
        do {
            let newListener = try NWListener(using: parameters)
            newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                Task { await self?.listenerChanged(state, port: newListener?.port?.rawValue, generation: generation) }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                ConnectionReader(connection: connection, limits: limits) { request in
                    await self.process(request, expectedGeneration: generation)
                }.start(on: self.queue)
            }
            listener = newListener
            persistent.bindMode = bindMode; persistent.requestedPort = port; persistent.shouldRun = true
            try saveState()
            newListener.start(queue: queue)
        } catch {
            runtime = .init(state: .failed, bindMode: bindMode, error: error.localizedDescription)
            throw AutomationIngressError.network(error.localizedDescription)
        }
    }

    public func stop() throws {
        listenerGeneration &+= 1
        cancelCIFollowUps()
        listener?.cancel(); listener = nil
        runtime = .init(state: .stopped, bindMode: persistent.bindMode)
        persistent.shouldRun = false
        persistent.ciFollowUps = []
        try saveState()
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

    private func listenerChanged(_ state: NWListener.State, port: UInt16?, generation: UInt64) {
        guard generation == listenerGeneration else { return }
        switch state {
        case .ready:
            runtime = .init(state: .running, bindMode: persistent.bindMode, port: port)
            restoreCIFollowUps(generation: generation)
        case .failed(let error):
            listenerGeneration &+= 1
            cancelCIFollowUps()
            runtime = .init(state: .failed, bindMode: persistent.bindMode, error: error.localizedDescription); listener = nil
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
        let route = routeID.flatMap { id in persistent.routes.first { $0.id == id && $0.enabled } }
        let revision = routeID.map { routeRevisions[$0, default: 0] }
        do {
            guard request.method == "POST" else { throw AutomationIngressError.unsupportedMethod }
            guard request.headers["transfer-encoding"] == nil else { throw AutomationIngressError.invalidRequest }
            guard request.headers["content-type"]?.lowercased().split(separator: ";").first?.trimmingCharacters(in: .whitespaces) == "application/json" else {
                throw AutomationIngressError.unsupportedContentType
            }
            guard let route else { throw AutomationIngressError.invalidRoute }
            guard allowRate(route.id, now: now) else { throw AutomationIngressError.rateLimited }
            let secret: Data
            do { secret = try await secrets.secret(for: route.secretReference) }
            catch { throw AutomationIngressError.missingSecret }
            // Keychain may suspend. Revocation, replacement, or disable/re-enable must
            // invalidate the old admission even if the route's values look identical again.
            guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                  persistent.routes.contains(route), route.enabled else { throw AutomationIngressError.invalidRoute }
            guard !secret.isEmpty else { throw AutomationIngressError.missingSecret }
            let admissionTime = self.now()
            let auth = try AutomationIngressSignatureVerifier.verify(provider: route.provider, request: request,
                                                                      secret: secret, now: admissionTime,
                                                                      replayWindow: limits.replayWindow)
            let nonceKey = "\(route.id.uuidString.lowercased()):\(auth.nonce)"
            let bodyKey = auth.bodyReplayDigest.map { "github-body-v1:\(route.id.uuidString.lowercased()):\($0)" }
            let nonceKeys = [nonceKey] + (bodyKey.map { [$0] } ?? [])
            pruneNonces(now: admissionTime)
            guard nonceKeys.allSatisfy({ persistent.usedNonces[$0] == nil }) else { throw AutomationIngressError.replay }
            var event = try AutomationIngressEventNormalizer.event(route: route, request: request,
                                                                    nonce: auth.nonce, now: admissionTime)
            var pendingCI: (configuration: GitHubCIConfiguration, sha: String, eventID: String?)?
            if let configuration = route.githubCI,
               ["workflow_run", "check_suite", "check_run", "status"].contains(request.headers["x-github-event"] ?? "") {
                guard route.provider == .github else { throw AutomationIngressError.invalidRoute }
                do {
                    let token = try await secrets.secret(for: configuration.tokenReference)
                    guard let text = String(data: token, encoding: .utf8) else { throw GitHubCIVerificationError.unavailable }
                    var verification = try await githubCI.verification(event: event, request: request, configuration: configuration, token: text)
                    event = verification.event
                    if verification.pending {
                        // Briefly recheck a qualified current-head snapshot once;
                        // longer-running checks still need another webhook.
                        try await Task.sleep(for: .seconds(1))
                        guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                              persistent.routes.contains(route), route.enabled, !Task.isCancelled else {
                            throw AutomationIngressError.invalidRoute
                        }
                        verification = try await githubCI.verification(event: event, request: request,
                                                                       configuration: configuration, token: text)
                        event = verification.event
                    }
                    if let sha = verification.pendingSHA { pendingCI = (configuration, sha, nil) }
                    else if followUpDeliveryStatus != nil, let sha = verification.verifiedSHA {
                        pendingCI = (configuration, sha, event.externalEventID)
                    }
                } catch {
                    // Keep failed reads retryable, without consuming a durable nonce
                    // or allowing the old single-workflow CI classification through.
                    guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                          persistent.routes.contains(route) else { throw AutomationIngressError.invalidRoute }
                    throw AutomationIngressError.network(GitHubCIVerificationError.response.rawValue)
                }
                guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                      persistent.routes.contains(route), !Task.isCancelled else { throw AutomationIngressError.invalidRoute }
                guard nonceKeys.allSatisfy({ persistent.usedNonces[$0] == nil }) else { throw AutomationIngressError.replay }
            }
            // Reject an unavailable execution context before reserving the
            // signed delivery, allowing the original sender to retry it.
            let admissible = await preflight(event)
            guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                  persistent.routes.contains(route), route.enabled, !Task.isCancelled else { throw AutomationIngressError.invalidRoute }
            guard admissible else { throw AutomationIngressError.busy }
            if let candidate = pendingCI, let expectedID = candidate.eventID {
                // Avoid another GitHub read when preflight already outlived the
                // signed request or a concurrent delivery already reserved it.
                _ = try AutomationIngressSignatureVerifier.verify(provider: route.provider, request: request,
                                                                    secret: secret, now: self.now(),
                                                                    replayWindow: limits.replayWindow)
                guard nonceKeys.allSatisfy({ persistent.usedNonces[$0] == nil }) else { throw AutomationIngressError.replay }
                // The preflight can suspend after the two original CI snapshots.
                // Re-read the head and one full snapshot, then compare its digest
                // to the already validated result before handing it off.
                do {
                    let token = try await secrets.secret(for: candidate.configuration.tokenReference)
                    guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                          persistent.routes.contains(route), route.enabled, !Task.isCancelled else { throw AutomationIngressError.invalidRoute }
                    guard let text = String(data: token, encoding: .utf8) else { throw GitHubCIVerificationError.unavailable }
                    let confirmation = try await githubCI.verification(event: event, request: request,
                        configuration: candidate.configuration, token: text, confirmingPreviousSnapshot: true)
                    guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                          persistent.routes.contains(route), route.enabled, !Task.isCancelled else { throw AutomationIngressError.invalidRoute }
                    guard confirmation.verifiedSHA == candidate.sha, confirmation.event.externalEventID == expectedID else {
                        throw AutomationIngressError.busy
                    }
                    event = confirmation.event
                } catch let error as AutomationIngressError { throw error }
                catch {
                    guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
                          persistent.routes.contains(route), route.enabled, !Task.isCancelled else { throw AutomationIngressError.invalidRoute }
                    throw AutomationIngressError.network(GitHubCIVerificationError.response.rawValue)
                }
            }
            // Context lookup can suspend; do not admit a signed request whose
            // freshness window expired during that wait.
            _ = try AutomationIngressSignatureVerifier.verify(provider: route.provider, request: request,
                                                                secret: secret, now: self.now(),
                                                                replayWindow: limits.replayWindow)
            guard nonceKeys.allSatisfy({ persistent.usedNonces[$0] == nil }) else { throw AutomationIngressError.replay }
            let reservationTime = self.now()
            // Persist the verified candidate together with both replay keys
            // before yielding to the sink. A crash during the handoff can then
            // resume verification without retaining the webhook or credentials.
            let previousFollowUps = persistent.ciFollowUps
            var ciClaim: (key: CIFollowUpKey, id: UUID, isNew: Bool)?
            if let candidate = pendingCI {
                let key = CIFollowUpKey(routeID: route.id, sha: candidate.sha)
                let existingItem = (persistent.ciFollowUps ?? []).first { $0.routeID == key.routeID && $0.sha == key.sha }
                let existing = existingItem != nil
                // One durable item represents one admitted delivery for this
                // route/head. Do not merge concurrent arrivals while a prior
                // verification or result is still unresolved.
                if followUpDeliveryStatus != nil, existing {
                    throw AutomationIngressError.busy
                }
                if existing || (persistent.ciFollowUps ?? []).count < Self.maximumCIFollowUps {
                    if !existing {
                        persistent.ciFollowUps = (persistent.ciFollowUps ?? []) + [
                            .init(routeID: key.routeID, sha: key.sha, createdAt: event.occurredAt, attempts: 0, eventID: candidate.eventID)]
                    }
                    ciClaim = (key, UUID(), !existing)
                } else {
                    try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now,
                                      disposition: .rejected, reason: "CI follow-up capacity reached"))
                    if followUpDeliveryStatus != nil { throw AutomationIngressError.busy }
                    pendingCI = nil
                }
            }
            for key in nonceKeys { persistent.usedNonces[key] = reservationTime }
            do { try saveState() }
            catch {
                for key in nonceKeys { persistent.usedNonces[key] = nil }
                persistent.ciFollowUps = previousFollowUps
                throw error
            }
            if let ciClaim {
                ciAdmissionClaims[ciClaim.key, default: []].insert(ciClaim.id)
                if ciClaim.isNew { ciUnacceptedAdmissions.insert(ciClaim.key) }
            }
            pendingNonces.formUnion(nonceKeys)
            defer { pendingNonces.subtract(nonceKeys) }
            let queued = await sink(event)
            if !queued {
                // Only a confirmed rejection is safe to release. Keep a shared
                // candidate if another admitted delivery still owns or accepted it.
                let previousFollowUps = persistent.ciFollowUps
                if let ciClaim, releaseCIAdmission(key: ciClaim.key, id: ciClaim.id, accepted: false) {
                    persistent.ciFollowUps?.removeAll { $0.routeID == ciClaim.key.routeID && $0.sha == ciClaim.key.sha }
                }
                for key in nonceKeys { persistent.usedNonces[key] = nil }
                do { try saveState() }
                catch {
                    for key in nonceKeys { persistent.usedNonces[key] = reservationTime }
                    persistent.ciFollowUps = previousFollowUps
                    throw error
                }
                throw AutomationIngressError.busy
            }
            if let ciClaim { _ = releaseCIAdmission(key: ciClaim.key, id: ciClaim.id, accepted: true) }
            for key in nonceKeys { persistent.usedNonces[key] = max(reservationTime, self.now()) }
            try saveState()
            if let pendingCI, let revision {
                try scheduleCIFollowUp(request: request, event: event, route: route, configuration: pendingCI.configuration,
                                       sha: pendingCI.sha, generation: generation, revision: revision)
            }
            try record(.init(routeID: route.id, provider: route.provider, receivedAt: now,
                             disposition: .accepted, reason: "queued", externalEventID: event.externalEventID))
            return route.provider == .linear
                ? .init(200, "OK", json: #"{"accepted":true}"#)
                : .init(202, "Accepted", json: #"{"accepted":true}"#)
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

    /// Returns true only when the last unaccepted admission may be removed.
    private func releaseCIAdmission(key: CIFollowUpKey, id: UUID, accepted: Bool) -> Bool {
        guard ciAdmissionClaims[key]?.remove(id) != nil else { return false }
        if accepted { ciUnacceptedAdmissions.remove(key) }
        guard ciAdmissionClaims[key]?.isEmpty == true else { return false }
        ciAdmissionClaims.removeValue(forKey: key)
        return ciUnacceptedAdmissions.remove(key) != nil && ciFollowUps[key] == nil
    }

    private func cancelCIFollowUps(routeID: UUID? = nil) {
        let keys = ciFollowUps.keys.filter { routeID == nil || $0.routeID == routeID }
        for key in keys { ciFollowUps.removeValue(forKey: key)?.task.cancel() }
        let claims = ciAdmissionClaims.keys.filter { routeID == nil || $0.routeID == routeID }
        for key in claims { ciAdmissionClaims.removeValue(forKey: key); ciUnacceptedAdmissions.remove(key) }
    }

    private func scheduleCIFollowUp(request: AutomationHTTPRequest, event: AutomationEvent, route: AutomationIngressRoute,
                                    configuration: GitHubCIConfiguration, sha: String, generation: UInt64, revision: UInt64) throws {
        let key = CIFollowUpKey(routeID: route.id, sha: sha)
        guard generation == listenerGeneration, revision == routeRevisions[route.id, default: 0],
              route.enabled, persistent.routes.contains(route), ciFollowUps[key] == nil else { return }
        let pending = persistent.ciFollowUps ?? []
        let alreadyPersisted = pending.contains { $0.routeID == route.id && $0.sha == sha }
        guard alreadyPersisted || pending.count < Self.maximumCIFollowUps else {
            try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now(),
                              disposition: .rejected, reason: "CI follow-up capacity reached"))
            return
        }
        if !alreadyPersisted {
            persistent.ciFollowUps = pending + [.init(routeID: route.id, sha: sha, createdAt: event.occurredAt, attempts: 0)]
            do { try saveState() } catch { persistent.ciFollowUps = pending; throw error }
        }
        let id = UUID(), delay = ciFollowUpDelay
        let task = Task { [weak self] in
            var exhausted = true, retainForRestart = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { exhausted = false; break }
                guard !Task.isCancelled else { exhausted = false; break }
                // A terminal probe exits the loop; a retained copy only waits
                // and does not spend another GitHub verification attempt.
                let probe = await self?.probeCIFollowUpDelivery(key: key, id: id, route: route, generation: generation, revision: revision) ?? .cancelled
                if probe == .consumed || probe == .cancelled { exhausted = false; break }
                if probe == .expired { break }
                if probe == .waiting { continue }
                let claim = await self?.claimCIFollowUpAttempt(key: key, id: id)
                if claim == .persistenceFailed { exhausted = false; retainForRestart = true; break }
                guard claim == .allowed else { break }
                let outcome = await self?.checkCIFollowUp(key: key, id: id, request: request, event: event,
                                                          route: route, configuration: configuration,
                                                          generation: generation, revision: revision) ?? .done
                if outcome == .done { exhausted = false; break }
                if outcome == .retainForRestart { exhausted = false; retainForRestart = true; break }
            }
            await self?.finishCIFollowUp(key: key, id: id, route: route, exhausted: exhausted, retainForRestart: retainForRestart)
        }
        ciFollowUps[key] = .init(id: id, task: task)
    }

    private func finishCIFollowUp(key: CIFollowUpKey, id: UUID, route: AutomationIngressRoute, exhausted: Bool, retainForRestart: Bool) {
        guard ciFollowUps[key]?.id == id else { return }
        ciFollowUps.removeValue(forKey: key)
        if !retainForRestart {
            let previous = persistent.ciFollowUps
            persistent.ciFollowUps?.removeAll { $0.routeID == key.routeID && $0.sha == key.sha }
            do { try saveState() } catch { persistent.ciFollowUps = previous }
        }
        if exhausted {
            try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now(),
                              disposition: .rejected, reason: "CI follow-up expired before a verified result was delivered"))
        }
    }

    /// Claim before contacting GitHub so repeated restarts cannot reset the budget.
    private func claimCIFollowUpAttempt(key: CIFollowUpKey, id: UUID) -> CIAttemptClaim {
        guard ciFollowUps[key]?.id == id, let index = persistent.ciFollowUps?.firstIndex(where: {
            $0.routeID == key.routeID && $0.sha == key.sha
        }), let item = persistent.ciFollowUps?[index], item.attempts < Self.maximumCIFollowUpAttempts,
            now().timeIntervalSince(item.createdAt) >= 0,
            now().timeIntervalSince(item.createdAt) <= Self.maximumCIFollowUpAge else { return .expired }
        persistent.ciFollowUps?[index].attempts += 1
        do { try saveState(); return .allowed }
        catch { persistent.ciFollowUps?[index] = item; return .persistenceFailed }
    }

    private func probeCIFollowUpDelivery(key: CIFollowUpKey, id: UUID, route: AutomationIngressRoute,
                                         generation: UInt64, revision: UInt64) async -> CIDeliveryProbe {
        func currentItem() -> CIPendingFollowUp? {
            guard !Task.isCancelled, ciFollowUps[key]?.id == id, generation == listenerGeneration,
                  revision == routeRevisions[route.id, default: 0], route.enabled, persistent.routes.contains(route) else { return nil }
            return persistent.ciFollowUps?.first { $0.routeID == key.routeID && $0.sha == key.sha }
        }
        guard let item = currentItem() else { return .cancelled }
        let age = now().timeIntervalSince(item.createdAt)
        guard let status = followUpDeliveryStatus, let eventID = item.eventID else {
            return age >= 0 && age <= Self.maximumCIFollowUpAge ? .missing : .expired
        }
        let delivery = await status(route.id, eventID)
        guard let current = currentItem(), current.eventID == eventID else { return .cancelled }
        // A durable claim remains an acknowledgement even if polling resumed
        // after the deadline; expiry must only block new delivery attempts.
        if case .consumed = delivery { return .consumed }
        let currentAge = now().timeIntervalSince(current.createdAt)
        guard currentAge >= 0, currentAge <= Self.maximumCIFollowUpAge else { return .expired }
        switch delivery {
        case .missing: return .missing
        case .retained: return .waiting
        case .consumed: return .consumed
        }
    }

    /// Reconstruct only the fields needed for a fresh branch-head verification;
    /// the signed webhook body, headers and credentials are never persisted here.
    private func restoreCIFollowUps(generation: UInt64) {
        for item in persistent.ciFollowUps ?? [] {
            // A delayed ready callback must not start a candidate while its
            // live admission is still waiting for an explicit sink outcome.
            if ciUnacceptedAdmissions.contains(.init(routeID: item.routeID, sha: item.sha)) { continue }
            guard let route = persistent.routes.first(where: { $0.id == item.routeID && $0.enabled && $0.provider == .github }),
                  let configuration = route.githubCI,
                  (item.attempts < Self.maximumCIFollowUpAttempts || (followUpDeliveryStatus != nil && item.eventID != nil)),
                  now().timeIntervalSince(item.createdAt) >= 0,
                  now().timeIntervalSince(item.createdAt) <= Self.maximumCIFollowUpAge,
                  let body = try? JSONSerialization.data(withJSONObject: ["repository": ["full_name": configuration.repository],
                      "state": "success", "sha": item.sha]),
                  let payload = try? JSONSerialization.data(withJSONObject: ["repo": configuration.repository, "event": "unknown"]) else {
                persistent.ciFollowUps?.removeAll { $0.routeID == item.routeID && $0.sha == item.sha }
                try? saveState()
                continue
            }
            let request = AutomationHTTPRequest(method: "POST", path: route.path,
                headers: ["x-github-event": "status"], body: body)
            let event = AutomationEvent(connectorID: route.id, kind: "github", externalEventID: "restored-ci",
                payloadJSON: payload, occurredAt: item.createdAt)
            try? scheduleCIFollowUp(request: request, event: event, route: route, configuration: configuration,
                                    sha: item.sha, generation: generation, revision: routeRevisions[route.id, default: 0])
        }
    }

    private func checkCIFollowUp(key: CIFollowUpKey, id: UUID, request: AutomationHTTPRequest, event: AutomationEvent,
                                 route: AutomationIngressRoute, configuration: GitHubCIConfiguration,
                                 generation: UInt64, revision: UInt64) async -> CIFollowUpOutcome {
        func current() -> Bool {
            !Task.isCancelled && ciFollowUps[key]?.id == id && generation == listenerGeneration
                && revision == routeRevisions[route.id, default: 0] && route.enabled && persistent.routes.contains(route)
        }
        func withinAge() -> Bool {
            guard let item = persistent.ciFollowUps?.first(where: { $0.routeID == key.routeID && $0.sha == key.sha }) else { return false }
            let age = now().timeIntervalSince(item.createdAt)
            guard age >= 0, age <= Self.maximumCIFollowUpAge else {
                try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now(),
                                  disposition: .rejected, reason: "CI follow-up expired before a verified result was delivered"))
                return false
            }
            return true
        }
        guard current() else { return .done }
        do {
            // Resolve consent before reading GitHub so a slow lookup never
            // turns a previously verified branch snapshot into a late result.
            let admissible = await followUpPreflight()
            guard current(), withinAge() else { return .done }
            guard admissible else { return .retry }
            let token = try await secrets.secret(for: configuration.tokenReference)
            guard current() else { return .done }
            guard let text = String(data: token, encoding: .utf8) else { return .retry }
            let result = try await githubCI.verification(event: event, request: request, configuration: configuration, token: text)
            guard current(), withinAge() else { return .done }
            if result.pending { return .retry }
            // A changed branch head or an empty snapshot is not a CI result.
            guard result.verified else { return .done }
            if followUpDeliveryStatus != nil {
                guard let index = persistent.ciFollowUps?.firstIndex(where: { $0.routeID == key.routeID && $0.sha == key.sha }),
                      let previous = persistent.ciFollowUps?[index] else { return .done }
                persistent.ciFollowUps?[index].eventID = result.event.externalEventID
                do { try saveState() }
                catch { persistent.ciFollowUps?[index] = previous; return .retainForRestart }
            }
            let retained = await sink(result.event)
            if retained {
                try? record(.init(routeID: route.id, provider: route.provider, receivedAt: now(),
                                  disposition: .accepted, reason: "queued CI follow-up", externalEventID: result.event.externalEventID))
            }
            guard current() else { return .done }
            return retained && followUpDeliveryStatus == nil ? .done : .retry
        } catch { return current() ? .retry : .done }
    }

    private func allowRate(_ id: UUID, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-60)
        var bucket = (rateBuckets[id] ?? []).filter { $0 >= cutoff }
        guard bucket.count < limits.requestsPerMinutePerRoute else { rateBuckets[id] = bucket; return false }
        bucket.append(now); rateBuckets[id] = bucket; return true
    }
    private func pruneNonces(now: Date) {
        persistent.usedNonces = persistent.usedNonces.filter {
            pendingNonces.contains($0.key) || now.timeIntervalSince($0.value) <= limits.replayWindow
        }
    }
    private func record(_ entry: AutomationIngressAuditEntry) throws {
        let previous = auditEntries
        auditEntries.append(entry)
        if auditEntries.count > Self.maximumAuditEntries { auditEntries.removeFirst(auditEntries.count - Self.maximumAuditEntries) }
        do { try Self.write(auditEntries, to: auditURL) }
        catch {
            auditEntries = previous
            throw AutomationIngressError.persistence("Unable to persist webhook audit log: \(error.localizedDescription)")
        }
    }
    private func saveState() throws {
        do { try Self.write(persistent, to: stateURL) }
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
        case .invalidRoute: .init(404, "Not Found", json: #"{"accepted":false,"error":"not_found"}"#)
        case .persistence, .network: .init(500, "Internal Server Error", json: #"{"accepted":false,"error":"internal"}"#)
        default: .init(400, "Bad Request", json: #"{"accepted":false,"error":"invalid_request"}"#)
        }
    }
}

private final class ConnectionReader: @unchecked Sendable {
    private let connection: NWConnection
    private let limits: AutomationIngressLimits
    private let handler: @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse
    private var buffer = Data()
    init(connection: NWConnection, limits: AutomationIngressLimits,
         handler: @escaping @Sendable (AutomationHTTPRequest) async -> AutomationHTTPResponse) {
        self.connection = connection; self.limits = limits; self.handler = handler
    }
    func start(on queue: DispatchQueue) {
        connection.stateUpdateHandler = { [self] state in
            if case .ready = state { receive() }
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            switch AutomationHTTPRequestParser.parse(self.buffer, limits: self.limits) {
            case .complete(let request):
                Task { self.finish(await self.handler(request)) }
            case .rejected(let error):
                let response = error == .bodyTooLarge
                    ? AutomationHTTPResponse(413, "Content Too Large", json: #"{"accepted":false,"error":"too_large"}"#)
                    : AutomationHTTPResponse(400, "Bad Request", json: #"{"accepted":false,"error":"invalid_request"}"#)
                self.finish(response)
            case .incomplete:
                if complete || error != nil { self.connection.cancel() }
                else { self.receive() }
            }
        }
    }
    private func finish(_ response: AutomationHTTPResponse) {
        connection.send(content: response.encoded, completion: .contentProcessed { [connection] _ in
            connection.stateUpdateHandler = nil
            connection.cancel()
        })
    }
}
