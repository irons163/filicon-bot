import CryptoKit
import Foundation
import Testing
import FiliconAccount
@testable import FiliconAutomations

private final class TeamsGraphFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let body: String
        if url.host == "login.microsoftonline.com" {
            body = #"{"access_token":"fixture-token","token_type":"Bearer","expires_in":3600}"#
        } else if url.host == "graph.microsoft.com", url.path == "/v1.0/me" {
            body = #"{"id":"cccccccc-0000-0000-0000-000000000001"}"#
        } else if url.host == "graph.microsoft.com", url.path == "/v1.0/organization" {
            body = #"{"value":[{"id":"aaaaaaaa-0000-0000-0000-000000000001"}]}"#
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct TeamsFixtureSecrets: AutomationIngressSecretProvider {
    func secret(for reference: String) async throws -> Data { Data("teams-fixture-secret".utf8) }
}

private final class TeamsAuthorityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var authority: AutomationIngressAuthority?
    func set(_ value: AutomationIngressAuthority) { lock.withLock { authority = value } }
    func get() -> AutomationIngressAuthority? { lock.withLock { authority } }
}

private final class TeamsCommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    private let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func commit(_ operation: () throws -> Void) throws {
        let shouldWait = lock.withLock { if used { return false }; used = true; return true }
        if shouldWait {
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
        }
        try operation()
    }
    func hasEntered() -> Bool { entered.wait(timeout: .now()) == .success }
}

private actor TeamsContextGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?

    func pauseOnce() async {
        guard !entered else { return }
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor TeamsFixtureExecutor: AutomationRunExecutor {
    let box: TeamsAuthorityBox
    let gate: TeamsCommitGate?
    let contextGate: TeamsContextGate?
    var identityLease: MicrosoftTeamsIdentityLease?
    var accountID = "filicon-account"
    var expiry: Date?
    var seen: [UUID] = []
    init(box: TeamsAuthorityBox, lease: MicrosoftTeamsIdentityLease?, gate: TeamsCommitGate? = nil,
         contextGate: TeamsContextGate? = nil) {
        self.box = box; self.identityLease = lease; self.gate = gate
        self.contextGate = contextGate
    }
    func eventScope() async throws -> AutomationEventScope {
        .init(accountID: accountID, ingressAuthority: box.get(), teamsIdentityLease: identityLease, teamsAccountExpiry: expiry,
              commit: { [gate] operation in if let gate { try gate.commit(operation) } else { try operation() } })
    }
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        seen.append(automation.id); return .init(detail: "isolated fixture")
    }
    func execute(_ request: AutomationRunRequest) async throws -> AutomationExecutionResult {
        try request.eventExecutionFence?.check()
        return try await execute(automation: request.automation, prompt: request.prompt, events: request.events)
    }
    func spendGuardContext(for automation: Automation) async throws -> AutomationSpendGuardContext {
        await contextGate?.pauseOnce()
        return .init()
    }
    func observed() -> [UUID] { seen }
    func discardIdentity() { identityLease = nil }
    func expireAccount() { expiry = Date(timeIntervalSince1970: 1) }
    func switchAccount(_ id: String) { accountID = id }
}

@Suite("Verified Teams event authorization")
struct TeamsVerifiedAuthorizationTests {
    private actor RecoveryProofs {
        var tokens: (signedRoute: AutomationIngressRecoveryIdentity, verifiedTeams: AutomationIngressRecoveryIdentity)?

        func record(signedRoute: AutomationIngressRecoveryIdentity, verifiedTeams: AutomationIngressRecoveryIdentity) {
            tokens = (signedRoute, verifiedTeams)
        }
    }

    private let tenant = UUID(uuidString: "aaaaaaaa-0000-0000-0000-000000000001")!
    private let client = UUID(uuidString: "bbbbbbbb-0000-0000-0000-000000000001")!
    private let user = UUID(uuidString: "cccccccc-0000-0000-0000-000000000001")!
    private let other = UUID(uuidString: "dddddddd-0000-0000-0000-000000000001")!

    private func identity() async throws -> (MicrosoftTeamsIdentityCoordinator, MicrosoftTeamsVerifiedIdentity, MicrosoftTeamsIdentityLease) {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TeamsGraphFixture.self]
        let coordinator = MicrosoftTeamsIdentityCoordinator(session: URLSession(configuration: config))
        let redirect = URL(string: "http://127.0.0.1:39871/oauth/callback")!
        let request = try await coordinator.begin(accountID: "filicon-account", tenantID: tenant, clientID: client, redirectURI: redirect)
        let callback = URL(string: "\(redirect)?code=fixture&state=\(request.state)")!
        let identity = try await coordinator.complete(callbackURL: callback, accountID: "filicon-account")
        let lease = try await coordinator.lease(for: identity, accountID: "filicon-account")
        return (coordinator, identity, lease)
    }

    private func request(route: AutomationIngressRoute, userID: String?, tenantID: UUID, id: String) -> AutomationHTTPRequest {
        var sender: [String: Any] = ["id": "29:user"]
        if let userID { sender["aadObjectId"] = userID }
        let object: [String: Any] = [
            "type": "message", "id": id, "channelId": "msteams", "text": "deploy now", "from": sender,
            "conversation": ["id": "19:conversation", "conversationType": "channel"],
            "channelData": ["tenant": ["id": tenantID.uuidString], "team": ["id": "19:team"], "channel": ["id": "19:channel"]],
            "authenticated": true
        ]
        let body = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let signature = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data("teams-fixture-secret".utf8)))
        return .init(method: "POST", path: route.path, headers: ["content-type": "application/json",
            "authorization": "HMAC " + Data(signature).base64EncodedString()], body: body)
    }

    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-teams-verified-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func recoveryRequiresOriginalTeamsLeaseAccountAndDeadline() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let account = "filicon-account"
        let (coordinator, verified, lease) = try await identity()
        let (otherCoordinator, _, newLogin) = try await identity()
        defer { withExtendedLifetime((coordinator, otherCoordinator)) {} }
        let accountExpiry = Date().addingTimeInterval(600)
        lease.restrictToHostExpiry(accountExpiry)
        let proofBox = TeamsAuthorityBox(), recovered = RecoveryProofs()
        let state = root.appending(path: "ingress.json")
        let audit = root.appending(path: "audit.json")
        let ingress = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: TeamsFixtureSecrets(),
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = proofBox.get() else { return false }
                do {
                    let route = try authority.retainRoute(admission, event: event)
                    let teams = try authority.authorizeTeamsEvent(admission, event: event, accountID: account,
                                                                 identity: verified, identityLease: lease)
                    let signedOnly = try route.recoveryIdentity(event: event)
                    let authenticated = try route.recoveryIdentity(event: event, teamsAuthorization: teams)
                    await recovered.record(signedRoute: signedOnly, verifiedTeams: authenticated)
                    return true
                } catch { return false }
            })
        proofBox.set(ingress.admissionAuthority)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        #expect(await ingress.process(request(route: route, userID: user.uuidString, tenantID: tenant, id: "verified-recovery")).status == 200)
        let tokens = await recovered.tokens
        let captured = try #require(tokens)
        let bytes = try JSONEncoder().encode(captured.verifiedTeams)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("fixture-secret"))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("deploy now"))
        let receipt = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let key = try #require(receipt["receiptKey"] as? String), content = try #require(receipt["receiptContent"] as? String)
        var expired = receipt
        var teams = try #require(expired["teams"] as? [String: Any])
        #expect(abs((teams["expiresAt"] as? TimeInterval ?? 0) - accountExpiry.timeIntervalSinceReferenceDate) < 0.001)
        teams["expiresAt"] = 1
        expired["teams"] = teams
        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: TeamsFixtureSecrets(), sink: { _ in false })
        let restored = try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self, from: bytes)
        let expiredIdentity = try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self,
            from: JSONSerialization.data(withJSONObject: expired))
        let authority = reopened.admissionAuthority
        #expect(restored.requiresTeamsIdentity && !captured.signedRoute.requiresTeamsIdentity)
        var count = 0
        try authority.commitRecoveredRoute(restored, trustedReceiptKey: key, trustedReceiptContent: content,
            accountID: account, teamsLease: lease) { count += 1 }
        #expect(throws: AutomationIngressError.invalidRoute) {
            try authority.commitRecoveredRoute(captured.signedRoute, trustedReceiptKey: key, trustedReceiptContent: content,
                accountID: account, teamsLease: lease) { count += 1 }
        }
        #expect(throws: MicrosoftTeamsIdentityError.authorizationRejected) {
            try authority.commitRecoveredRoute(restored, trustedReceiptKey: key, trustedReceiptContent: content) { count += 1 }
        }
        #expect(throws: MicrosoftTeamsIdentityError.authorizationRejected) {
            try authority.commitRecoveredRoute(restored, trustedReceiptKey: key, trustedReceiptContent: content,
                accountID: account, teamsLease: newLogin) { count += 1 }
        }
        #expect(throws: MicrosoftTeamsIdentityError.authorizationRejected) {
            try authority.commitRecoveredRoute(restored, trustedReceiptKey: key, trustedReceiptContent: content,
                accountID: "other", teamsLease: lease) { count += 1 }
        }
        #expect(throws: MicrosoftTeamsIdentityError.expired) {
            try authority.commitRecoveredRoute(expiredIdentity, trustedReceiptKey: key, trustedReceiptContent: content,
                accountID: account, teamsLease: lease) { count += 1 }
        }
        await coordinator.invalidate()
        #expect(throws: MicrosoftTeamsIdentityError.superseded) {
            try authority.commitRecoveredRoute(restored, trustedReceiptKey: key, trustedReceiptContent: content,
                accountID: account, teamsLease: lease) { count += 1 }
        }
        #expect(count == 1)
    }

    @Test(arguments: ["matching", "wrong-user", "wrong-tenant", "missing-user", "revoked", "account-expired", "restart", "account-switch", "route-replaced", "revoked-mixed", "mixed-or", "commit-race"])
    func signedIngressRequiresCurrentMatchedIdentityAtAdmissionAndExecution(mode: String) async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let (coordinator, verified, lease) = try await identity()
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = TeamsAuthorityBox(), gate = mode == "commit-race" ? TeamsCommitGate() : nil
        let executor = TeamsFixtureExecutor(box: box, lease: lease, gate: gate)
        let trigger = try TeamsAutomationTrigger(tenantID: tenant.uuidString, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        var routine = try await service.save(.init(agentID: UUID(), name: "Restricted", prompt: "No inference",
            trigger: .platform(.microsoftTeams(trigger))))
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "ingress.json"),
            auditURL: root.appending(path: "audit.json"), secrets: TeamsFixtureSecrets(), idempotentDurableSink: true,
            verifiedSink: { event, admission in
                guard let authority = box.get(), let routeLease = try? authority.retainRoute(admission, event: event) else { return false }
                let authorization = try? authority.authorizeTeamsEvent(admission, event: event, accountID: "filicon-account",
                                                                        identity: verified, identityLease: lease)
                if ["wrong-user", "wrong-tenant", "missing-user"].contains(mode) {
                    #expect(authorization == nil)
                } else {
                    #expect(authorization != nil)
                    let altered = AutomationEvent(connectorID: event.connectorID, kind: event.kind,
                        externalEventID: "altered", payloadJSON: event.payloadJSON, occurredAt: event.occurredAt)
                    #expect((try? authority.authorizeTeamsEvent(admission, event: altered, accountID: "filicon-account",
                        identity: verified, identityLease: lease)) == nil)
                }
                let scope = AutomationEventScope(accountID: "filicon-account", ingressLease: routeLease, ingressAuthority: authority,
                    teamsAuthorization: authorization, teamsIdentityLease: lease,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        var unrestricted: Automation?
        if mode == "revoked-mixed" {
            unrestricted = try await service.save(.init(agentID: UUID(), name: "Generic", prompt: "No inference",
                trigger: .event(.init(connectorID: route.id, kind: "microsoftTeams"))))
        }
        if mode == "mixed-or" {
            routine.trigger = .anyOf([.platform(.microsoftTeams(trigger)), .event(.init(connectorID: route.id, kind: "microsoftTeams"))])
            routine = try await service.save(routine)
        }
        let sender = mode == "missing-user" ? nil : (mode == "wrong-user" ? other.uuidString : user.uuidString)
        let eventTenant = mode == "wrong-tenant" ? other : tenant
        #expect(await ingress.process(request(route: route, userID: sender, tenantID: eventTenant, id: "event-1")).status == 200)
        await hub.cancel()
        if ["revoked", "revoked-mixed", "mixed-or"].contains(mode) { await coordinator.invalidate() }
        if mode == "account-expired" { await executor.expireAccount() }
        if mode == "restart" { await executor.discardIdentity() }
        if mode == "account-switch" {
            await executor.switchAccount("other-account"); await coordinator.invalidate(); await executor.switchAccount("filicon-account")
        }
        if mode == "route-replaced" {
            let snapshot = try #require(await ingress.routeSnapshots().first)
            _ = try await ingress.replaceRoute(route, expecting: snapshot)
        }
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let runs: [AutomationRun]
        if let gate {
            let pending = Task { await restored.retryPendingEvents(executor: executor) }
            defer { gate.release.signal(); pending.cancel() }
            var entered = false
            for _ in 0..<300 {
                if gate.hasEntered() { entered = true; break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(entered)
            await coordinator.invalidate()
            gate.release.signal()
            runs = await pending.value
            #expect(await restored.retryPendingEvents(executor: executor).isEmpty)
        } else {
            runs = await restored.retryPendingEvents(executor: executor)
        }
        if mode == "matching" || mode == "mixed-or" {
            #expect(runs.map(\.automationID) == [routine.id])
            #expect(await executor.observed() == [routine.id])
        } else if mode == "revoked-mixed" {
            #expect(runs.map(\.automationID) == [unrestricted?.id].compactMap { $0 })
            #expect(await executor.observed() == [unrestricted?.id].compactMap { $0 })
        } else {
            #expect(runs.isEmpty)
            #expect(await executor.observed().isEmpty)
        }
    }

    @Test func tickWithNoTeamsWorkCannotRetireAConcurrentAuthorizedDelivery() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let (coordinator, verified, lease) = try await identity()
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = TeamsAuthorityBox(), gate = TeamsContextGate()
        let ready = TeamsFixtureExecutor(box: box, lease: lease)
        let earlierTick = TeamsFixtureExecutor(box: box, lease: nil, contextGate: gate)
        let connector = UUID()
        let regular = try await service.save(.init(agentID: UUID(), name: "Generic", prompt: "Fixture",
            trigger: .event(.init(connectorID: connector, kind: "ready"))))
        let trigger = try TeamsAutomationTrigger(tenantID: tenant.uuidString, teamIDs: ["19:team"],
            channelIDs: ["19:channel"], messageContains: "deploy")
        let restricted = try await service.save(.init(agentID: UUID(), name: "Restricted", prompt: "Fixture",
            trigger: .platform(.microsoftTeams(trigger))))
        let event = AutomationEvent(connectorID: connector, kind: "ready", externalEventID: "first", payloadJSON: Data("{}".utf8))
        #expect(await service.enqueueEvents([event], executor: ready))

        let ingress = try AutomationIngressController(stateURL: root.appending(path: "ingress.json"),
            auditURL: root.appending(path: "audit.json"), secrets: TeamsFixtureSecrets(), idempotentDurableSink: true,
            verifiedSink: { event, admission in
                guard let authority = box.get(),
                      let retained = try? authority.retainRoute(admission, event: event),
                      let authorization = try? authority.authorizeTeamsEvent(admission, event: event, accountID: verified.accountID,
                                                                             identity: verified, identityLease: lease) else { return false }
                let scope = AutomationEventScope(accountID: verified.accountID, ingressLease: retained, ingressAuthority: authority,
                    teamsAuthorization: authorization, teamsIdentityLease: lease,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await service.enqueueEvents([event], executor: ready, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let running = Task { await service.retryPendingEvents(executor: earlierTick) }
        defer { running.cancel(); Task { await gate.release() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        #expect(await ingress.process(request(route: route, userID: user.uuidString, tenantID: tenant, id: "later")).status == 200)
        await gate.release()
        #expect(await running.value.map(\.automationID) == [regular.id])
        #expect(await service.retryPendingEvents(executor: ready).map(\.automationID) == [restricted.id])
        #expect(await service.retryPendingEvents(executor: ready).isEmpty)
        await coordinator.invalidate()
    }

    @Test func unsignedJSONAndGenericSignedRoutesCannotForgeTeamsUser() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let (coordinator, verified, lease) = try await identity()
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = TeamsAuthorityBox(), executor = TeamsFixtureExecutor(box: box, lease: lease)
        let trigger = try TeamsAutomationTrigger(tenantID: tenant.uuidString, teamIDs: ["19:team"], messageContains: "deploy")
        _ = try await service.save(.init(agentID: UUID(), name: "Restricted", prompt: "No inference", trigger: .platform(.microsoftTeams(trigger))))
        let payload = Data("{\"supportedEvent\":true,\"authenticated\":true,\"tenantId\":\"\(tenant)\",\"teamId\":\"19:team\",\"text\":\"deploy\"}".utf8)
        let forged = AutomationEvent(connectorID: UUID(), kind: "microsoftTeams", externalEventID: "forged", payloadJSON: payload)
        #expect(await service.fire(events: [forged], executor: executor).isEmpty)
        #expect(await executor.observed().isEmpty)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "ingress.json"),
            auditURL: root.appending(path: "audit.json"), secrets: TeamsFixtureSecrets(), idempotentDurableSink: true,
            verifiedSink: { event, admission in
                guard let authority = box.get(), let routeLease = try? authority.retainRoute(admission, event: event) else { return false }
                let authorization = try? authority.authorizeTeamsEvent(admission, event: event, accountID: "filicon-account",
                                                                        identity: verified, identityLease: lease)
                #expect(authorization == nil)
                let scope = AutomationEventScope(accountID: "filicon-account", ingressLease: routeLease, ingressAuthority: authority,
                    teamsAuthorization: authorization, teamsIdentityLease: lease,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        let route = try await ingress.saveRoute(.init(name: "Generic", provider: .generic, secretReference: "fixture"))
        let generic = try JSONSerialization.data(withJSONObject: ["kind": "microsoftTeams", "externalEventID": "generic-forged",
            "payload": try JSONSerialization.jsonObject(with: payload)])
        let timestamp = Int64(Date().timeIntervalSince1970), nonce = "generic-forged"
        let request = AutomationHTTPRequest(method: "POST", path: route.path, headers: [
            "content-type": "application/json", "x-filicon-timestamp": String(timestamp), "x-filicon-nonce": nonce,
            "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                secret: Data("teams-fixture-secret".utf8), timestamp: timestamp, nonce: nonce, body: generic)
        ], body: generic)
        #expect(await ingress.process(request).status == 202)
        await hub.cancel()
        #expect(await service.retryPendingEvents(executor: executor).isEmpty)
        #expect(await executor.observed().isEmpty)
        withExtendedLifetime(coordinator) {}
    }
}
