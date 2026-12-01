import CryptoKit
import Foundation
import Network
import Testing
@testable import FiliconAutomations

private actor IngressEventProbe {
    private(set) var events: [AutomationEvent] = []
    private var accepting = true
    func setAccepting(_ value: Bool) { accepting = value }
    func append(_ event: AutomationEvent) -> Bool {
        guard accepting else { return false }
        events.append(event)
        return true
    }
}

private actor IngressAdmissionProbe {
    private(set) var delivery: (AutomationEvent, AutomationIngressAdmission)?
    private var continuation: CheckedContinuation<Void, Never>?
    func receive(_ event: AutomationEvent, _ admission: AutomationIngressAdmission) async -> Bool {
        delivery = (event, admission)
        await withCheckedContinuation { continuation = $0 }
        return true
    }
    func release() { continuation?.resume(); continuation = nil }
}

private func ingressSemaphoreSignaled(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now()) == .success
}

private struct FixedIngressSecrets: AutomationIngressSecretProvider {
    let value: Data
    func secret(for reference: String) async throws -> Data { value }
}

private actor BlockingIngressSecrets: AutomationIngressSecretProvider {
    private let value: Data
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var requested = false
    init(value: Data) { self.value = value }
    func secret(for reference: String) async throws -> Data {
        if requested { return value }
        requested = true
        await withCheckedContinuation { continuation = $0 }
        return value
    }
    func release() { continuation?.resume(); continuation = nil }
}

@Suite("Automation ingress")
struct AutomationIngressTests {
    private let secret = Data("webhook-secret".utf8)

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func hmac(_ body: Data) -> String {
        HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: secret))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func request(provider: AutomationIngressProvider, route: AutomationIngressRoute,
                         body: Data, now: Date = Date(), nonce: String = UUID().uuidString) -> AutomationHTTPRequest {
        var headers = ["content-type": "application/json"]
        switch provider {
        case .generic:
            let timestamp = Int64(now.timeIntervalSince1970)
            headers["x-filicon-timestamp"] = String(timestamp)
            headers["x-filicon-nonce"] = nonce
            headers["x-filicon-signature"] = AutomationIngressSignatureVerifier.genericSignature(
                secret: secret, timestamp: timestamp, nonce: nonce, body: body
            )
        case .microsoftTeams:
            let digest = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: secret))
            headers["authorization"] = "HMAC " + Data(digest).base64EncodedString()
        case .slack:
            let timestamp = String(Int64(now.timeIntervalSince1970))
            headers["x-slack-request-timestamp"] = timestamp
            headers["x-slack-request-id"] = nonce
            headers["x-slack-signature"] = "v0=" + hmac(Data("v0:\(timestamp):".utf8) + body)
        case .github:
            headers["x-hub-signature-256"] = "sha256=" + hmac(body)
            headers["x-github-delivery"] = nonce
            headers["x-github-event"] = "pull_request"
        case .linear:
            headers["linear-signature"] = hmac(body)
            headers["linear-delivery"] = nonce
        case .sentry:
            headers["sentry-hook-signature"] = hmac(body)
            headers["request-id"] = nonce
            headers["sentry-hook-resource"] = "issue"
        case .pagerDuty:
            headers["x-pagerduty-signature"] = "v1=bad, v1=" + hmac(body)
            headers["x-webhook-id"] = nonce
        }
        return .init(method: "POST", path: route.path, headers: headers, body: body)
    }

    private func json(_ event: AutomationEvent) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: event.payloadJSON) as? [String: Any])
    }

    @Test(arguments: [AutomationIngressProvider.generic, .microsoftTeams])
    func verifiedAdmissionBindsExactEventIssuerRouteAndLifetime(provider: AutomationIngressProvider) async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "state"), audit = directory.appending(path: "audit")
        let probe = IngressAdmissionProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), verifiedSink: { event, admission in
                await probe.receive(event, admission)
            })
        let other = try AutomationIngressController(stateURL: state, auditURL: directory.appending(path: "other-audit"),
            secrets: FixedIngressSecrets(value: secret)) { _ in true }
        let route = try await controller.saveRoute(.init(name: "Fixture", provider: provider, secretReference: "keychain:fixture"))
        let body = if provider == .microsoftTeams {
            Data(#"{"type":"message","id":"t-1","channelId":"msteams","text":"deploy","from":{"id":"29:user"},"conversation":{"id":"19:conversation","conversationType":"channel"},"channelData":{"tenant":{"id":"aaaaaaaa-0000-0000-0000-000000000001"},"team":{"id":"19:team"},"channel":{"id":"19:channel"}}}"#.utf8)
        } else {
            Data(#"{"kind":"deploy","externalEventID":"fixture-1","payload":{"text":"fixture"}}"#.utf8)
        }
        let valid = request(provider: provider, route: route, body: body)
        var headers = valid.headers
        headers[provider == .microsoftTeams ? "authorization" : "x-filicon-signature"] = "invalid"
        #expect(await controller.process(.init(method: "POST", path: route.path, headers: headers, body: body)).status == 401)
        #expect(await probe.delivery == nil)
        let task = Task { await controller.process(valid) }
        defer { Task { await probe.release() }; task.cancel() }
        for _ in 0..<300 {
            if await probe.delivery != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let (event, admission) = try #require(await probe.delivery)
        let routeLease = try controller.admissionAuthority.retainRoute(admission, event: event)
        let recovery = try routeLease.recoveryIdentity(event: event)
        let encoded = try JSONEncoder().encode(recovery)
        let encodedText = String(decoding: encoded, as: UTF8.self)
        #expect(!encodedText.contains("keychain:fixture"))
        #expect(!encodedText.contains("deploy"))
        let restored = try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self, from: encoded)
        var recoveredCommitted = false
        if provider == .microsoftTeams {
            #expect(throws: AutomationIngressError.invalidRoute) {
                try other.admissionAuthority.commitRecoveredRoute(restored, event: event) { recoveredCommitted = true }
            }
            #expect(!recoveredCommitted)
        } else {
            try other.admissionAuthority.commitRecoveredRoute(restored, event: event) { recoveredCommitted = true }
            #expect(recoveredCommitted)
        }
        // Independently encode WorkflowService's existing receipt fields to
        // prove recovery works without retaining the original event body.
        struct ReceiptKey: Encodable { let connector: UUID; let externalID: String }
        struct ReceiptContent: Encodable { let kind: String; let payload: Data }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func digest<T: Encodable>(_ value: T) throws -> String {
            SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
        }
        let receiptKey = try digest(ReceiptKey(connector: event.connectorID, externalID: event.externalEventID))
        let receiptContent = try digest(ReceiptContent(kind: event.kind, payload: event.payloadJSON))
        var receiptCommitted = false
        if provider == .microsoftTeams {
            #expect(throws: AutomationIngressError.invalidRoute) {
                try other.admissionAuthority.commitRecoveredRoute(restored, trustedReceiptKey: receiptKey,
                    trustedReceiptContent: receiptContent) { receiptCommitted = true }
            }
            #expect(!receiptCommitted)
        } else {
            try other.admissionAuthority.commitRecoveredRoute(restored, trustedReceiptKey: receiptKey,
                trustedReceiptContent: receiptContent) { receiptCommitted = true }
            #expect(receiptCommitted)
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commitRecoveredRoute(restored, trustedReceiptKey: String(repeating: "0", count: 64),
                trustedReceiptContent: receiptContent) { Issue.record("Wrong receipt committed") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commitRecoveredRoute(restored, trustedReceiptKey: receiptKey,
                trustedReceiptContent: String(repeating: "0", count: 64)) { Issue.record("Wrong content committed") }
        }
        var committed = false
        try controller.admissionAuthority.commit(admission, event: event) { committed = true }
        #expect(committed)
        let forged = AutomationEvent(connectorID: event.connectorID, kind: event.kind,
            externalEventID: event.externalEventID, payloadJSON: Data("{}".utf8), occurredAt: event.occurredAt)
        #expect(throws: AutomationIngressError.invalidRoute) {
            try controller.admissionAuthority.commit(admission, event: forged) { Issue.record("Forged event committed") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commit(admission, event: event) { Issue.record("Wrong issuer committed") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commitRecoveredRoute(restored, event: forged) { Issue.record("Changed event committed") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            _ = try routeLease.recoveryIdentity(event: forged)
        }
        let snapshot = try #require(await controller.routeSnapshots().first)
        _ = try await controller.replaceRoute(route, expecting: snapshot)
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commitRecoveredRoute(restored, event: event) { Issue.record("Replaced route recovered") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try other.admissionAuthority.commitRecoveredRoute(restored, trustedReceiptKey: receiptKey,
                trustedReceiptContent: receiptContent) { Issue.record("Replaced route recovered from receipt") }
        }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try controller.admissionAuthority.commit(admission, event: event) { Issue.record("Replaced route committed") }
        }
        await probe.release()
        #expect(await task.value.status == (provider == .microsoftTeams ? 200 : 202))
        #expect(throws: AutomationIngressError.invalidRoute) {
            try controller.admissionAuthority.commit(admission, event: event) { Issue.record("Expired handoff committed") }
        }
    }

    @Test func stoppingIngressRevokesAnInFlightAdmission() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let probe = IngressAdmissionProbe()
        let controller = try AutomationIngressController(stateURL: directory.appending(path: "state"),
            auditURL: directory.appending(path: "audit"), secrets: FixedIngressSecrets(value: secret),
            verifiedSink: { event, admission in await probe.receive(event, admission) })
        let route = try await controller.saveRoute(.init(name: "Generic", provider: .generic, secretReference: "keychain:test"))
        let inbound = request(provider: .generic, route: route,
            body: Data(#"{"kind":"deploy","externalEventID":"g-1","payload":{}}"#.utf8))
        let task = Task { await controller.process(inbound) }
        defer { Task { await probe.release() }; task.cancel() }
        for _ in 0..<300 {
            if await probe.delivery != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let (event, admission) = try #require(await probe.delivery)
        try await controller.stop()
        #expect(throws: AutomationIngressError.invalidRoute) {
            try controller.admissionAuthority.commit(admission, event: event) { Issue.record("Stopped ingress committed") }
        }
        await probe.release()
        #expect(await task.value.status == 202)
    }

    @Test func routeReplacementWaitsForVerifiedDurableCommit() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "state"), probe = IngressAdmissionProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: directory.appending(path: "audit"),
            secrets: FixedIngressSecrets(value: secret), verifiedSink: { event, admission in
                await probe.receive(event, admission)
            })
        let route = try await controller.saveRoute(.init(name: "Generic", provider: .generic, secretReference: "keychain:test"))
        let peer = try AutomationIngressController(stateURL: state, auditURL: directory.appending(path: "peer-audit"),
            secrets: FixedIngressSecrets(value: secret)) { _ in true }
        let snapshot = try #require(await peer.routeSnapshots().first)
        let inbound = request(provider: .generic, route: route,
            body: Data(#"{"kind":"deploy","externalEventID":"g-1","payload":{}}"#.utf8))
        let pending = Task { await controller.process(inbound) }
        defer { Task { await probe.release() }; pending.cancel() }
        for _ in 0..<300 {
            if await probe.delivery != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let (event, admission) = try #require(await probe.delivery)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let replacementFinished = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let commit = Task.detached {
            try controller.admissionAuthority.commit(admission, event: event) {
                entered.signal()
                guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
        }
        var didEnter = false
        for _ in 0..<300 {
            if ingressSemaphoreSignaled(entered) { didEnter = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(didEnter)
        let replace = Task.detached {
            defer { replacementFinished.signal() }
            return try await peer.replaceRoute(route, expecting: snapshot)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!ingressSemaphoreSignaled(replacementFinished))
        release.signal()
        try await commit.value
        _ = try await replace.value
        #expect(throws: AutomationIngressError.invalidRoute) {
            try controller.admissionAuthority.commit(admission, event: event) { Issue.record("Old route committed") }
        }
        await probe.release()
        #expect(await pending.value.status == 202)
    }

    @Test func parserEnforcesFramingHeaderAndBodyLimits() {
        let limits = AutomationIngressLimits(maximumBodyBytes: 1_024, maximumHeaderBytes: 4_096)
        let valid = Data("POST /hooks/id HTTP/1.1\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}".utf8)
        guard case .complete(let parsed) = AutomationHTTPRequestParser.parse(valid, limits: limits) else {
            Issue.record("Expected a complete request"); return
        }
        #expect(parsed.body == Data("{}".utf8))

        let oversized = Data("POST / HTTP/1.1\r\nContent-Length: 1025\r\n\r\n".utf8)
        #expect({ if case .rejected(.bodyTooLarge) = AutomationHTTPRequestParser.parse(oversized, limits: limits) { true } else { false } }())
        let duplicate = Data("POST / HTTP/1.1\r\nContent-Length: 0\r\nContent-Length: 0\r\n\r\n".utf8)
        #expect({ if case .rejected(.invalidRequest) = AutomationHTTPRequestParser.parse(duplicate, limits: limits) { true } else { false } }())
        let trailing = Data("POST / HTTP/1.1\r\nContent-Length: 0\r\n\r\nx".utf8)
        #expect({ if case .rejected(.invalidRequest) = AutomationHTTPRequestParser.parse(trailing, limits: limits) { true } else { false } }())
    }

    @Test func everyProviderVerifiesAndNormalizesItsDocumentedEnvelope() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let vectors: [(AutomationIngressProvider, String, [String: Any])] = [
            (.generic, #"{"kind":"deploy","externalEventID":"g-1","payload":{"environment":"prod"}}"#, ["environment": "prod"]),
            (.slack, #"{"type":"event_callback","event_id":"E1","event":{"type":"app_mention","channel":"C1","user":"U1","text":"hello"}}"#, ["channel": "C1"]),
            (.github, #"{"action":"opened","repository":{"full_name":"acme/app"},"sender":{"login":"octo"},"pull_request":{"merged":false}}"#, ["event": "pr-opened"]),
            (.linear, #"{"type":"Issue","webhookId":"l-1","webhookTimestamp":1800000000000,"data":{"id":"ISSUE","teamId":"TEAM"}}"#, ["event": "issue"]),
            (.sentry, #"{"action":"created","data":{"issue":{"id":"123","project":{"id":"456","slug":"api"}}}}"#, ["event": "created", "eventCase": "issueCreated", "projectId": "456"]),
            (.pagerDuty, #"{"event":{"id":"p-1","event_type":"incident.triggered","resource_type":"incident","data":{"id":"INC","type":"incident","service":{"id":"SVC","type":"service_reference"}}}}"#, ["event": "incident.triggered", "eventCase": "incidentTriggered", "serviceId": "SVC", "incidentId": "INC"]),
            (.microsoftTeams, #"{"type":"message","id":"t-1","channelId":"msteams","text":"deploy","from":{"id":"29:user"},"conversation":{"id":"19:conversation","conversationType":"channel"},"channelData":{"tenant":{"id":"aaaaaaaa-0000-0000-0000-000000000001"},"team":{"id":"19:team"},"channel":{"id":"19:channel"}}}"#, ["tenantId": "aaaaaaaa-0000-0000-0000-000000000001"]),
        ]

        for (provider, rawBody, expected) in vectors {
            let route = AutomationIngressRoute(name: provider.rawValue, provider: provider, secretReference: "keychain:test")
            let body = Data(rawBody.utf8)
            let inbound = request(provider: provider, route: route, body: body, now: now)
            let auth = try AutomationIngressSignatureVerifier.verify(provider: provider, request: inbound,
                                                                      secret: secret, now: now)
            let event = try AutomationIngressEventNormalizer.event(route: route, request: inbound,
                                                                    nonce: auth.nonce, now: now)
            #expect(event.kind == (provider == .generic ? "deploy" : provider.eventKind))
            let payload = try json(event)
            if provider == .microsoftTeams {
                #expect(try #require(payload["supportedEvent"] as? Bool))
                #expect(try !#require(payload["authenticated"] as? Bool))
            }
            if provider == .slack {
                #expect(try #require(payload["isMention"] as? Bool))
                #expect(try #require(payload["supportedEvent"] as? Bool))
            }
            for (key, value) in expected {
                #expect(payload[key].map(String.init(describing:)) == String(describing: value))
            }
        }
    }

    @Test func invalidSignaturesAndSuppliedStaleTimestampsAreRejected() throws {
        let route = AutomationIngressRoute(name: "GitHub", provider: .github, secretReference: "keychain:test")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var valid = request(provider: .github, route: route, body: Data("{}".utf8), now: now)
        var headers = valid.headers
        headers["x-filicon-timestamp"] = "1"
        valid = .init(method: valid.method, path: valid.path, headers: headers, body: valid.body)
        do {
            _ = try AutomationIngressSignatureVerifier.verify(provider: .github, request: valid, secret: secret, now: now)
            Issue.record("Expected stale timestamp rejection")
        } catch let error as AutomationIngressError { #expect(error == .staleRequest) }

        headers["x-filicon-timestamp"] = nil
        headers["x-hub-signature-256"] = "sha256=wrong"
        let invalid = AutomationHTTPRequest(method: "POST", path: route.path, headers: headers, body: valid.body)
        do {
            _ = try AutomationIngressSignatureVerifier.verify(provider: .github, request: invalid, secret: secret, now: now)
            Issue.record("Expected signature rejection")
        } catch let error as AutomationIngressError { #expect(error == .unauthorized) }
    }

    @Test(arguments: AutomationIngressProvider.allCases)
    func requestsWithoutProviderSignatureDoNotReadTheSigningSecret(provider: AutomationIngressProvider) async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = ClosureAutomationIngressSecretProvider { _ in
            Issue.record("Request without a provider signature reached the credential store")
            return secret
        }
        let controller = try AutomationIngressController(
            stateURL: directory.appending(path: "state"), auditURL: directory.appending(path: "audit"),
            secrets: secrets
        ) { _ in
            Issue.record("Request without a provider signature reached the sink")
            return false
        }
        let route = try await controller.saveRoute(.init(name: "Fixture", provider: provider, secretReference: "keychain:test"))
        let request = AutomationHTTPRequest(method: "POST", path: route.path,
            headers: ["content-type": "application/json", "authorization": "Bearer fixture"], body: Data("{}".utf8))
        #expect(await controller.process(request).status == 401)
    }

    @Test func replayAuditAndRoutesSurviveRestartWithoutPersistingSignatures() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "ingress.json"), audit = directory.appending(path: "audit.json")
        let probe = IngressEventProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret)) { await probe.append($0) }
        let route = try await controller.saveRoute(.init(name: "Slack", provider: .slack, secretReference: "keychain:slack"))
        var inbound = request(provider: .slack, route: route,
                              body: Data(#"{"event_id":"E","event":{"type":"app_mention"}}"#.utf8))
        var headers = inbound.headers
        headers["x-slack-request-id"] = nil
        inbound = .init(method: inbound.method, path: inbound.path, headers: headers, body: inbound.body)
        #expect(await controller.process(inbound).status == 202)

        let signature = try #require(inbound.headers["x-slack-signature"])
        #expect(!String(decoding: try Data(contentsOf: state), as: UTF8.self).contains(signature))
        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret)) { _ in true }
        #expect(await reopened.routes().map(\.id) == [route.id])
        let retry = request(provider: .slack, route: route, body: inbound.body, now: .now.addingTimeInterval(1))
        #expect(await reopened.process(retry).status == 401)
        #expect(await reopened.audits().map(\.disposition) == [.rejected, .accepted])
    }

    @Test(arguments: [false, true])
    func slackRetryAcknowledgesOnlyCompletedHandoff(durable: Bool) async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "ingress.json"), audit = directory.appending(path: "audit.json")
        let probe = IngressAdmissionProbe()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), limits: .init(requestsPerMinutePerRoute: 1),
            now: { now }, idempotentDurableSink: durable,
            verifiedSink: { await probe.receive($0, $1) })
        let route = try await controller.saveRoute(.init(name: "Slack", provider: .slack, secretReference: "keychain:slack"))
        let body = Data(#"{"type":"event_callback","event_id":"E1","event":{"type":"app_mention","channel":"C1","user":"U1","text":"fixture"}}"#.utf8)
        let callback = request(provider: .slack, route: route, body: body, now: now)
        let reencoded = Data(#"{"event_id":"E1", "type":"event_callback", "event":{"text":"fixture","user":"U1","channel":"C1","type":"app_mention"}}"#.utf8)
        let retry = request(provider: .slack, route: route, body: reencoded, now: now)
        let pending = Task { await controller.process(callback) }
        defer { Task { await probe.release() }; pending.cancel() }
        for _ in 0..<300 {
            if await probe.delivery != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await probe.delivery != nil)

        let peer = try AutomationIngressController(stateURL: state, auditURL: directory.appending(path: "retry-audit.json"),
            secrets: FixedIngressSecrets(value: secret), now: { now }, idempotentDurableSink: durable) { _ in
                Issue.record("A Slack retry reached another sink")
                return false
            }
        #expect(await controller.process(retry).status == 503)
        #expect(await peer.process(retry).status == 503)
        await probe.release()
        let accepted = await pending.value
        #expect(accepted.status == 200)
        #expect(await controller.process(retry).status == 200)

        let retryTime = now.addingTimeInterval(360)
        let retryAudit = directory.appending(path: "reopened-audit.json")
        let reopened = try AutomationIngressController(stateURL: state, auditURL: retryAudit,
            secrets: FixedIngressSecrets(value: secret), now: { retryTime }, idempotentDurableSink: durable) { _ in
                Issue.record("An acknowledged Slack retry reached the sink after restart")
                return false
            }
        let freshRetry = request(provider: .slack, route: route, body: reencoded, now: retryTime)
        let receipt = await reopened.process(freshRetry)
        #expect(receipt.status == 200)
        #expect(receipt.body == accepted.body)
        #expect(await reopened.audits().isEmpty)
        #expect(await controller.audits().filter { $0.disposition == .accepted }.count == 1)
        #expect(await reopened.process(callback).status == 401)

        var unsignedHeaders = freshRetry.headers
        unsignedHeaders.removeValue(forKey: "x-slack-signature")
        let unsigned = AutomationHTTPRequest(method: callback.method, path: callback.path,
                                                headers: unsignedHeaders, body: reencoded)
        #expect(await reopened.process(unsigned).status == 401)

        let oldRoute = try #require(try await controller.routeSnapshots().first)
        var renamed = route
        renamed.name = "Slack edited"
        _ = try await controller.replaceRoute(renamed, expecting: oldRoute)
        #expect(await reopened.process(freshRetry).status == 401)

        let future = now.addingTimeInterval(610)
        let later = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), now: { future }, idempotentDurableSink: durable) { _ in true }
        let fresh = Data(#"{"type":"event_callback","event_id":"E2","event":{"type":"message","channel":"C1","user":"U1","text":"new"}}"#.utf8)
        #expect(await later.process(request(provider: .slack, route: renamed, body: fresh, now: future)).status == 200)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((saved["usedNonces"] as? [String: Any])?.count == 1)
        #expect((saved["acknowledgedSlackCallbacks"] as? [String: Any])?.count == 1)
    }

    @Test func slackRetryPreservesBodyKeyedAcknowledgementsFromPreviousVersions() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "ingress.json"), audit = directory.appending(path: "audit.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), now: { now }) { _ in true }
        let route = try await controller.saveRoute(.init(name: "Slack", provider: .slack, secretReference: "keychain:slack"))
        let body = Data(#"{"type":"event_callback","event_id":"legacy","event":{"type":"message","channel":"C1","user":"U1","text":"old"}}"#.utf8)
        let callback = request(provider: .slack, route: route, body: body, now: now)
        let accepted = await controller.process(callback)
        #expect(accepted.status == 200)

        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let authentication = try AutomationIngressSignatureVerifier.verify(provider: .slack, request: callback,
            secret: secret, now: now)
        let legacyKey = "\(route.id.uuidString.lowercased()):\(authentication.nonce)"
        for field in ["usedNonces", "acknowledgedSlackCallbacks"] {
            let entries = try #require(saved[field] as? [String: Any])
            saved[field] = [legacyKey: try #require(entries.values.first)]
        }
        try JSONSerialization.data(withJSONObject: saved).write(to: state, options: .atomic)
        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), now: { now }) { _ in
                Issue.record("A previously acknowledged Slack delivery reached the sink")
                return false
            }
        let retry = await reopened.process(callback)
        #expect(retry.status == 200)
        #expect(retry.body == accepted.body)
    }

    @Test func slackControlRequestsAreVerifiedAndDoNotQueueRoutines() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "ingress.json"), audit = directory.appending(path: "audit.json")
        let probe = IngressEventProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret)) { await probe.append($0) }
        let route = try await controller.saveRoute(.init(name: "Slack", provider: .slack, secretReference: "keychain:slack"))
        let savedRoutes = try Data(contentsOf: state)
        let challenge = "setup-\"token-測試"
        let body = try JSONEncoder().encode(["type": "url_verification", "challenge": challenge, "token": "deprecated-fixture"])
        let verification = request(provider: .slack, route: route, body: body)
        let invalid = AutomationHTTPRequest(method: verification.method, path: verification.path,
            headers: ["content-type": "application/json"], body: body)
        #expect(await controller.process(invalid).status == 401)
        for _ in 0..<2 {
            let response = await controller.process(verification)
            #expect(response.status == 200)
            #expect(try JSONDecoder().decode([String: String].self, from: response.body) == ["challenge": challenge])
        }
        for malformed in [
            #"{"type":"url_verification","challenge":12}"#,
            #"{"type":"url_verification","challenge":""}"#,
            #"{"type":"url_verification","challenge":"setup","event":{}}"#,
            #"{"type":"event_callback","event":{"type":"app_mention"}}"#,
        ] {
            let response = await controller.process(request(provider: .slack, route: route, body: Data(malformed.utf8)))
            #expect(response.status == 400)
        }
        let limit = Data(#"{"type":"app_rate_limited","team_id":"T123","minute_rate_limited":1800000000,"api_app_id":"A123"}"#.utf8)
        #expect(await controller.process(request(provider: .slack, route: route, body: limit)).status == 200)
        #expect(await probe.events.isEmpty)
        #expect(try Data(contentsOf: state) == savedRoutes)
        #expect(await controller.audits().contains { $0.reason == "Slack event delivery rate limited" })
        #expect(!String(decoding: try Data(contentsOf: audit), as: UTF8.self).contains("deprecated-fixture"))
    }

    @Test func rateConcurrencyContentTypeAndTransferEncodingControlsApply() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let blocking = BlockingIngressSecrets(value: secret)
        let controller = try AutomationIngressController(
            stateURL: directory.appending(path: "state"), auditURL: directory.appending(path: "audit"),
            secrets: blocking,
            limits: .init(maximumConcurrentRequests: 1, requestsPerMinutePerRoute: 1)
        ) { _ in true }
        let route = try await controller.saveRoute(.init(name: "Generic", provider: .generic, secretReference: "keychain:test"))
        let first = request(provider: .generic, route: route, body: Data("{}".utf8), nonce: "one")
        let pending = Task { await controller.process(first) }
        while !(await blocking.requested) { await Task.yield() }
        #expect(await controller.process(request(provider: .generic, route: route, body: Data("{}".utf8), nonce: "two")).status == 503)
        await blocking.release()
        #expect(await pending.value.status == 202)
        #expect(await controller.process(request(provider: .generic, route: route, body: Data("{}".utf8), nonce: "three")).status == 429)

        var headers = first.headers
        headers["transfer-encoding"] = "chunked"
        #expect(await controller.process(.init(method: "POST", path: route.path, headers: headers, body: first.body)).status == 400)
        headers["transfer-encoding"] = nil; headers["content-type"] = "text/plain"
        #expect(await controller.process(.init(method: "POST", path: route.path, headers: headers, body: first.body)).status == 415)
    }

    @Test func teamsListenerRepliesOnlyAfterItAcceptsTheSignedMessage() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let probe = IngressEventProbe()
        let controller = try AutomationIngressController(
            stateURL: directory.appending(path: "state"), auditURL: directory.appending(path: "audit"),
            secrets: FixedIngressSecrets(value: secret), limits: .init(requestsPerMinutePerRoute: 2),
            idempotentDurableSink: true,
            verifiedSink: { event, _ in await probe.append(event) }
        )
        let route = try await controller.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "keychain:test"))
        try await controller.start()
        defer { Task { try? await controller.stop() } }
        for _ in 0..<200 where await controller.status().state != .running {
            try await Task.sleep(for: .milliseconds(5))
        }
        let endpoint = try #require(await controller.endpointURL(for: route.id))
        let body = Data(#"{"type":"message","id":"t-1","channelId":"msteams","text":"private fixture text","from":{"id":"29:user"},"conversation":{"id":"19:conversation","conversationType":"channel"},"channelData":{"tenant":{"id":"aaaaaaaa-0000-0000-0000-000000000001"},"team":{"id":"19:team"},"channel":{"id":"19:channel"}}}"#.utf8)
        let signed = request(provider: .microsoftTeams, route: route, body: body)
        var outbound = URLRequest(url: endpoint, timeoutInterval: 5)
        outbound.httpMethod = "POST"
        outbound.httpBody = body
        for (name, value) in signed.headers { outbound.setValue(value, forHTTPHeaderField: name) }

        var unsigned = outbound
        unsigned.setValue("invalid", forHTTPHeaderField: "Authorization")
        for _ in 0..<3 {
            let (_, rejected) = try await URLSession.shared.data(for: unsigned)
            #expect((rejected as? HTTPURLResponse)?.statusCode == 401)
        }
        #expect(await probe.events.isEmpty)
        await probe.setAccepting(false)
        let (failureBody, failure) = try await URLSession.shared.data(for: outbound)
        #expect((failure as? HTTPURLResponse)?.statusCode == 503)
        #expect(!String(decoding: failureBody, as: UTF8.self).contains("Filicon received"))
        #expect(await probe.events.isEmpty)

        await probe.setAccepting(true)
        let (data, response) = try await URLSession.shared.data(for: outbound)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let activity = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(activity == ["type": "message", "text": "Filicon received your message."])
        #expect(await probe.events.count == 1)

        let (_, replay) = try await URLSession.shared.data(for: outbound)
        #expect((replay as? HTTPURLResponse)?.statusCode == 401)
        #expect(await probe.events.count == 1)
        try await controller.stop()
    }

    @Test func teamsActivityReplayUsesScopedIdentityAcrossSerializationsAndRestart() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "state"), audit = directory.appending(path: "audit")
        let probe = IngressEventProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), limits: .init(requestsPerMinutePerRoute: 1),
            idempotentDurableSink: true, verifiedSink: { event, _ in await probe.append(event) })
        let route = try await controller.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "keychain:test"))
        let body = Data(#"{"type":"message","id":"activity-1","channelId":"msteams","text":"deploy","from":{"id":"29:user"},"conversation":{"id":"19:first","conversationType":"channel"},"channelData":{"tenant":{"id":"aaaaaaaa-0000-0000-0000-000000000001"},"team":{"id":"19:team"},"channel":{"id":"19:channel"}}}"#.utf8)
        let activity = try JSONSerialization.jsonObject(with: body)
        let reformatted = try JSONSerialization.data(withJSONObject: activity, options: [.prettyPrinted, .sortedKeys])
        #expect(reformatted != body)
        let first = request(provider: .microsoftTeams, route: route, body: body)
        let retry = request(provider: .microsoftTeams, route: route, body: reformatted)
        #expect(await controller.process(first).status == 200)
        #expect(await controller.process(retry).status == 401)

        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), limits: .init(requestsPerMinutePerRoute: 1),
            idempotentDurableSink: true, verifiedSink: { event, _ in await probe.append(event) })
        #expect(await reopened.process(retry).status == 401)
        #expect(await probe.events.count == 1)
        #expect(await reopened.audits().filter { $0.disposition == .accepted }.count == 1)

        let otherThread = Data(String(decoding: body, as: UTF8.self)
            .replacingOccurrences(of: "19:first", with: "19:second").utf8)
        #expect(await reopened.process(request(provider: .microsoftTeams, route: route, body: otherThread)).status == 200)
        let delivered = await probe.events
        #expect(delivered.count == 2)
        #expect(Set(delivered.map(\.externalEventID)).count == 2)
    }

    @Test func acceptedDeliverySurvivesAnAuditWriteFailure() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "state")
        let audit = directory.appending(path: "audit")
        let probe = IngressEventProbe()
        let controller = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), idempotentDurableSink: true) { await probe.append($0) }
        let route = try await controller.saveRoute(.init(name: "Fixture", provider: .generic, secretReference: "keychain:test"))
        let signed = request(provider: .generic, route: route, body: Data(#"{"kind":"fixture"}"#.utf8))
        try FileManager.default.createDirectory(at: audit, withIntermediateDirectories: false)
        #expect(await controller.process(signed).status == 202)
        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: FixedIngressSecrets(value: secret), idempotentDurableSink: true) { await probe.append($0) }
        #expect(await reopened.process(signed).status == 401)
        let another = request(provider: .generic, route: route, body: Data(#"{"kind":"fixture"}"#.utf8))
        #expect(await reopened.process(another).status == 202)
        #expect(await probe.events.count == 2)
    }

    @Test func listenerDefaultsToLoopbackAndLANRequiresExplicitOptIn() async throws {
        let directory = try root(); defer { try? FileManager.default.removeItem(at: directory) }
        let controller = try AutomationIngressController(
            stateURL: directory.appending(path: "state"), auditURL: directory.appending(path: "audit"),
            secrets: FixedIngressSecrets(value: secret)
        ) { _ in true }
        let route = try await controller.saveRoute(.init(name: "Generic", provider: .generic, secretReference: "keychain:test"))
        do {
            try await controller.start(bindMode: .localNetwork)
            Issue.record("Expected LAN opt-in rejection")
        } catch let error as AutomationIngressError { #expect(error == .localNetworkRequiresOptIn) }

        try await controller.start()
        for _ in 0..<200 where await controller.status().state != .running {
            try await Task.sleep(for: .milliseconds(5))
        }
        let endpoint = try #require(await controller.endpointURL(for: route.id))
        #expect(endpoint.host == "127.0.0.1")
        let body = Data(#"{"kind":"network","externalEventID":"net-1","payload":{}}"#.utf8)
        let signed = request(provider: .generic, route: route, body: body, nonce: "network-nonce")
        var outbound = URLRequest(url: endpoint)
        outbound.httpMethod = "POST"; outbound.httpBody = body
        for (key, value) in signed.headers { outbound.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: outbound)
        #expect((response as? HTTPURLResponse)?.statusCode == 202)
        #expect(String(decoding: data, as: UTF8.self).contains(#""accepted":true"#))
        try await controller.stop()
    }

    @Test func incompleteConnectionReleasesListenerCapacityAfterItsDeadline() async throws {
        let queue = DispatchQueue(label: "filicon.ingress.capacity-fixture")
        let accepted = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0)
        let peerClosed = DispatchSemaphore(value: 0)
        let pool = IngressConnectionPool(queue: queue, limits: .init(maximumConcurrentRequests: 1), lifetime: .seconds(3)) { _ in
            AutomationHTTPResponse(202, "Accepted", json: "{}")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel(); pool.close() }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { connection in
            pool.accept(connection)
            accepted.signal()
        }
        listener.start(queue: queue)

        func waitFor(_ signal: DispatchSemaphore) async throws {
            for _ in 0..<350 {
                if ingressSemaphoreSignaled(signal) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("The test connection did not signal before the deadline.")
            throw CancellationError()
        }
        try await waitFor(ready)
        let port = try #require(listener.port)
        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        defer { client.cancel() }
        client.stateUpdateHandler = { [weak client] state in
            switch state {
            case .ready:
                client?.receive(minimumIncompleteLength: 1, maximumLength: 128) { _, _, complete, error in
                    if complete || error != nil { peerClosed.signal() }
                }
            case .failed:
                peerClosed.signal()
            default:
                break
            }
        }
        client.start(queue: queue)
        try await waitFor(accepted)

        let url = try #require(URL(string: "http://127.0.0.1:\(port.rawValue)/fixture"))
        var request = URLRequest(url: url, timeoutInterval: 1)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let inUse = try? await URLSession.shared.data(for: request)
        #expect(inUse == nil)

        try await waitFor(peerClosed)
        let (_, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 202)
    }
}
