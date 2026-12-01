import Foundation
import CryptoKit
import AppKit
import SwiftUI
import Testing
import FiliconAccount
@testable import FiliconAgents
import FiliconAppServices
@testable import FiliconAutomations
import FiliconDomain
import FiliconProviderKit
import FiliconPersistence
@testable import Filicon

private final class TeamsAppGraphFixture: URLProtocol, @unchecked Sendable {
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

private actor TeamsAppSessionCache: AccountSecretStore {
    private var entries: [String: Data] = [:]
    private var readsUnavailable = false
    private var readGate: TeamsAppLaneGate?

    func read(_ key: String) async throws -> Data? {
        guard !readsUnavailable else { throw URLError(.cannotConnectToHost) }
        if let readGate {
            self.readGate = nil
            await readGate.hold()
        }
        return entries[key]
    }
    func write(_ value: Data, for key: String) async throws { entries[key] = value }
    func delete(_ key: String) async throws { entries[key] = nil }
    func setReadsUnavailable(_ unavailable: Bool) { readsUnavailable = unavailable }
    func pauseNextRead(with gate: TeamsAppLaneGate) { readGate = gate }
    var count: Int { entries.count }
}

private actor TeamsInferenceProbe {
    private var count = 0
    func record() { count += 1 }
    func calls() -> Int { count }
}

private actor TeamsAppLaneGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered = false
    func hold() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func isEntered() -> Bool { entered }
    func release() { continuation?.resume(); continuation = nil }
}

private actor TeamsAppWorkflowExecutor: AgentWorkflowStepExecutor {
    let gate: TeamsAppLaneGate?
    private(set) var runIDs: [UUID] = []

    init(gate: TeamsAppLaneGate? = nil) { self.gate = gate }

    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        runIDs.append(request.runID)
        if runIDs.count == 1 { await gate?.hold() }
        return "isolated workflow result"
    }
}

private struct TeamsAppInferenceFixture: AIProvider {
    var probe: TeamsInferenceProbe? = nil
    var descriptor: ProviderDescriptor { .init(id: "teams-fixture", displayName: "Teams fixture", requiresAPIKey: false, supportsToolCalling: true) }
    func models() async throws -> [AIModel] { [.init(id: "teams-fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe?.record()
                continuation.yield(.textDelta("isolated result")); continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    await probe?.record()
                    _ = try await executeTool(.init(id: "fixture-message", name: "SendMessage",
                        argumentsJSON: Data(#"{"text":"isolated result"}"#.utf8)))
                    continuation.yield(.textDelta("done")); continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor private final class TeamsBrowserFixture {
    var opened: [URL] = []
    var sendCallback = true
    func open(_ url: URL) -> Bool {
        opened.append(url)
        guard sendCallback, let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let redirect = query.first(where: { $0.name == "redirect_uri" })?.value,
              let state = query.first(where: { $0.name == "state" })?.value,
              var callback = URLComponents(string: redirect) else { return true }
        callback.queryItems = [.init(name: "code", value: "fixture"), .init(name: "state", value: state)]
        if let callbackURL = callback.url {
            Task.detached { _ = try? await URLSession.shared.data(from: callbackURL) }
        }
        return true
    }
}

@Suite("Teams account link", .serialized, .timeLimit(.minutes(1)))
@MainActor struct TeamsIdentityAppTests {
    private let tenant = "aaaaaaaa-0000-0000-0000-000000000001"
    private let client = "bbbbbbbb-0000-0000-0000-000000000001"

    private func model(_ root: URL, browser: TeamsBrowserFixture, credentials: KeychainCredentialStore? = nil,
                       sessionCache: TeamsAppSessionCache? = nil, loginRevision: UUID? = nil) throws -> AppModel {
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        try setSignedInAccount(on: model)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TeamsAppGraphFixture.self]
        model.teamsIdentityCoordinator = MicrosoftTeamsIdentityCoordinator(session: URLSession(configuration: config), sessionCache: sessionCache)
        if let loginRevision { model.accountRecoveryLoginRevisionOverride = { _ in loginRevision } }
        model.teamsOAuthBrowserOpener = { url in browser.open(url) }
        return model
    }

    private func setSignedInAccount(on model: AppModel) throws {
        var settings = model.settings; settings.scopeToAccount("filicon-account"); model.settings = settings
        model.accountState = .signedIn(.init(profile: try AccountProfile(id: "filicon-account"), expiresAt: Date().addingTimeInterval(3600)))
    }

    private func unusedPort() async throws -> UInt16 {
        let server = ChannelOAuthLoopbackServer()
        let redirect = try await server.start()
        let port = UInt16(try #require(redirect.port))
        server.cancel()
        try await Task.sleep(for: .milliseconds(100))
        return port
    }

    private func routineRequest(route: AutomationIngressRoute, id: String) throws -> AutomationHTTPRequest {
        let body = try JSONSerialization.data(withJSONObject: [
            "type": "message", "id": id, "channelId": "msteams", "text": "deploy now",
            "from": ["id": "29:user", "aadObjectId": "cccccccc-0000-0000-0000-000000000001"],
            "conversation": ["id": "19:conversation", "conversationType": "channel"],
            "channelData": ["tenant": ["id": tenant], "team": ["id": "19:team"], "channel": ["id": "19:channel"]]
        ], options: [.sortedKeys])
        let signature = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data("isolated-teams-secret".utf8)))
        return .init(method: "POST", path: route.path, headers: ["content-type": "application/json",
            "authorization": "HMAC " + Data(signature).base64EncodedString()], body: body)
    }

    @Test func linksGraphIdentityThroughTheRegisteredLocalCallbackAndRevokesOnAccountChange() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser)
        let port = try await unusedPort()
        await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port))
        #expect(browser.opened.count == 1)
        #expect(model.teamsIdentity?.accountID == "filicon-account")
        #expect(model.teamsIdentity?.tenantID.uuidString.lowercased() == tenant)
        #expect(model.teamsIdentity?.userID.uuidString.lowercased() == "cccccccc-0000-0000-0000-000000000001")
        #expect(!model.teamsIdentityConnecting)
        model.accountState = .loggedOut(retainedButRevoked: false)
        #expect(model.teamsIdentity == nil)
    }

    @Test func accountChangeCancelsAnInFlightMicrosoftLogin() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = TeamsBrowserFixture(); browser.sendCallback = false
        let model = try model(root, browser: browser), port = try await unusedPort()
        let task = Task { await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port)) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.opened.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.opened.count == 1)
        model.accountState = .loggedOut(retainedButRevoked: false)
        await task.value
        #expect(model.teamsIdentity == nil)
        #expect(!model.teamsIdentityConnecting)
    }

    @Test(arguments: [false, true])
    func restartUsesOnlyTheOptedInOriginalLoginAndDisconnectRevokesItsLease(resume: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TeamsAppSessionCache(), login = UUID(), browser = TeamsBrowserFixture()
        let original = try model(root, browser: browser, sessionCache: cache, loginRevision: login)
        let port = try await unusedPort()
        await original.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port), resumeAfterRestart: resume)
        let identity = try #require(original.teamsIdentity)
        let reopened = try model(root, browser: TeamsBrowserFixture(), sessionCache: cache, loginRevision: login)
        let restored = try await reopened.restoreTeamsRecoveryLease()
        #expect(await cache.count == (resume ? 1 : 0))
        if resume {
            let authorization = try #require(restored)
            let originalLease = try #require(await original.restoreTeamsRecoveryLease())
            #expect(authorization.id == originalLease.id)
            #expect(reopened.teamsIdentity?.expiresAt == identity.expiresAt)
            let relogged = try model(root, browser: TeamsBrowserFixture(), sessionCache: cache, loginRevision: UUID())
            #expect(try await relogged.restoreTeamsRecoveryLease() == nil)
            await reopened.disconnectTeamsIdentity()
            #expect(throws: CancellationError.self) {
                try originalLease.commit(accountID: identity.accountID, tenantID: identity.tenantID, userID: identity.userID) {}
            }
            #expect(try await original.restoreTeamsRecoveryLease() == nil)
            let coldStart = try model(root, browser: TeamsBrowserFixture(), sessionCache: cache, loginRevision: login)
            #expect(try await coldStart.restoreTeamsRecoveryLease() == nil)
            let deadline = ContinuousClock.now + .seconds(1)
            while await cache.count != 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await cache.count == 0)
        } else {
            #expect(restored == nil)
            #expect(original.hasCurrentTeamsIdentity)
        }
    }

    @Test func refusesLocalOrExpiredHostAccountsBeforeOpeningBrowser() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-host-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser)
        model.accountState = .signedIn(.init(profile: try AccountProfile(id: "filicon-account"), expiresAt: Date(timeIntervalSince1970: 1)))
        await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: "39871")
        #expect(browser.opened.isEmpty)
        #expect(!model.canConnectTeamsIdentity)
    }

    @Test(arguments: [false, true])
    func queuedTeamsWorkflowResumesOnlyWhileTheOriginalLinkRemainsAuthorized(revoked: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-workflow-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-workflow.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        let secret = "isolated-teams-workflow-fixture"
        try await credentials.set(secret, for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let cache = TeamsAppSessionCache(), login = UUID()
        let original = try model(root, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache, loginRevision: login)
        await original.bootstrap()
        try setSignedInAccount(on: original)
        let port = try await unusedPort()
        await original.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port), resumeAfterRestart: true)
        #expect(original.hasCurrentTeamsIdentity)
        let ingress = try #require(original.automationIngress)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(route.id.uuidString.lowercased()):microsoftTeams"
        _ = try await store.create(.init(id: "teams-test", name: "Teams workflow", trigger: .event(trigger), steps: [.prompt("handle")]))
        let gate = TeamsAppLaneGate(), executor = TeamsAppWorkflowExecutor(gate: gate)
        defer { Task { await gate.release() } }
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: executor, historyURL: root.appending(path: "runs.json")))
        original.workflowService = service

        func request(_ id: String) throws -> AutomationHTTPRequest {
            let body = try JSONSerialization.data(withJSONObject: [
                "type": "message", "id": id, "channelId": "msteams", "text": "test",
                "from": ["id": "29:user", "aadObjectId": "cccccccc-0000-0000-0000-000000000001"],
                "conversation": ["id": "19:conversation", "conversationType": "channel"],
                "channelData": ["tenant": ["id": tenant], "team": ["id": "19:team"], "channel": ["id": "19:channel"]]
            ], options: [.sortedKeys])
            let signature = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data(secret.utf8)))
            return .init(method: "POST", path: route.path, headers: ["content-type": "application/json",
                "authorization": "HMAC " + Data(signature).base64EncodedString()], body: body)
        }
        #expect(await ingress.process(try request("first")).status == 200)
        let firstDeadline = ContinuousClock.now + .seconds(5)
        while !(await gate.isEntered()), ContinuousClock.now < firstDeadline { try await Task.sleep(for: .milliseconds(10)) }
        let firstID = try #require(await executor.runIDs.first)
        #expect(await ingress.process(try request("second")).status == 200)
        let receipt = try Data(contentsOf: root.appending(path: "runs.json"))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let journal = try decoder.decode(AgentWorkflowRunDocument.self, from: receipt)
        let pending = try #require(journal.events?.values.first { $0.pending.contains { $0.runID != firstID } })
        let secondID = try #require(pending.pending.first { $0.runID != firstID }?.runID)
        let source = try #require(pending.recovery?.source)
        #expect(try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self, from: source).requiresTeamsIdentity)
        let copied = root.appending(path: "restart")
        try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
        for name in ["runs.json", "workflows.json", "automation-ingress.json", "workflow-direct-sessions.json",
                     "workflow-recovery-account.json", "teams-recovery-session.json"] {
            try FileManager.default.copyItem(at: root.appending(path: name), to: copied.appending(path: name))
        }
        #expect(!String(decoding: receipt, as: UTF8.self).contains("fixture-token"))
        #expect(!String(decoding: receipt, as: UTF8.self).contains(secret))
        await gate.release()

        let reopened = try model(copied, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache, loginRevision: login)
        let reopenedExecutor = TeamsAppWorkflowExecutor()
        let reopenedStore = try AgentWorkflowStore(persistenceURL: copied.appending(path: "workflows.json"))
        let runtime = try AgentWorkflowRuntime(executor: reopenedExecutor, historyURL: copied.appending(path: "runs.json"),
            preserveRecoverableEvents: true, requireRecoveryAccountRevision: true)
        let reopenedService = WorkflowService(store: reopenedStore, runtime: runtime, recoverWebhookEvents: true)
        await reopened.bootstrap()
        try setSignedInAccount(on: reopened)
        if revoked { await reopened.disconnectTeamsIdentity() }
        reopened.workflowService = reopenedService
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await reopenedService.runs().contains { $0.id == secondID && $0.status.isTerminal }),
              ContinuousClock.now < deadline {
            await reopened.reconcileAbandonedWorkflowEvents()
            try await Task.sleep(for: .milliseconds(20))
        }
        let history = await reopenedService.runs()
        #expect(history.first { $0.id == firstID }?.status == .failed)
        #expect(history.first { $0.id == secondID }?.status == (revoked ? .cancelled : .succeeded))
        #expect(await reopenedExecutor.runIDs == (revoked ? [] : [secondID]))
        try await credentials.remove(reference)
    }

    @Test func linkedAccountRunsOnlyItsSignedTeamsEventAndLogoutRetiresQueuedEvent() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-event-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Teams fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-link.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-teams-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser, credentials: credentials)
        await model.registry.register(TeamsAppInferenceFixture())
        await model.reloadWorkspaceData()
        let port = try await unusedPort()
        await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port))
        #expect(model.teamsIdentity != nil)
        let ingress = try #require(model.automationIngress)
        let automationFile = root.appending(path: "automations.json")
        let service = try AutomationService(storeURL: automationFile)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let trigger = try TeamsAutomationTrigger(tenantID: tenant, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        let routine = try await service.save(.init(agentID: agent.id, name: "Restricted", prompt: "No real inference", trigger: .platform(.microsoftTeams(trigger))))
        #expect(await ingress.process(try routineRequest(route: route, id: "first")).status == 200)
        let firstDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < firstDeadline {
            let status = await service.history(automationID: routine.id).first?.status
            if status != nil && status != .running { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let first = await service.history(automationID: routine.id)
        #expect(first.count == 1 && first.first?.status == AutomationRunStatus.ok)
        #expect(await ingress.process(try routineRequest(route: route, id: "second")).status == 200)
        model.accountState = .loggedOut(retainedButRevoked: false)
        let queueDeadline = ContinuousClock.now + .seconds(8)
        var remaining = 1
        while remaining > 0, ContinuousClock.now < queueDeadline {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: automationFile)) as? [String: Any])
            remaining = (object["pendingEvents"] as? [Any])?.count ?? -1
            if remaining > 0 { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(remaining == 0)
        #expect(await service.history(automationID: routine.id).count == 1)
        try await credentials.remove(reference)
    }

    @Test(arguments: ["authorized", "unavailable", "revoked", "other-login", "expired", "legacy"])
    func queuedRoutineRechecksTheOriginalTeamsLoginAfterRestart(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-routine-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Teams fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        let unrelatedAgent = if mode == "unavailable" {
            try await agents.create(name: "Generic fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        } else { nil as AgentProfile? }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-routine-restart.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-teams-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let cache = TeamsAppSessionCache(), login = UUID()
        let original = try model(root, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache, loginRevision: login)
        await original.registry.register(TeamsAppInferenceFixture())
        let port = try await unusedPort()
        await original.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port), resumeAfterRestart: true)
        let identity = try #require(original.teamsIdentity)
        let ingress = try #require(original.automationIngress)
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let trigger = try TeamsAutomationTrigger(tenantID: tenant, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        let routine = try await service.save(.init(agentID: agent.id, name: "Restricted", prompt: "No real inference", trigger: .platform(.microsoftTeams(trigger))))
        let unrelatedRoutine = if let unrelatedAgent {
            try await service.save(.init(agentID: unrelatedAgent.id, name: "Generic", prompt: "No real inference",
                trigger: .event(.init(connectorID: route.id, kind: "microsoftTeams"))))
        } else { nil as Automation? }
        #expect(await ingress.process(try routineRequest(route: route, id: "resume-event")).status == 200)

        let copied = root.appending(path: "reopened")
        try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
        for name in ["automations.json", "agents.json", "automation-ingress.json", "teams-recovery-session.json"] {
            try FileManager.default.copyItem(at: root.appending(path: name), to: copied.appending(path: name))
        }
        let journal = copied.appending(path: "automations.json")
        func readJournal() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
        }
        var document = try readJournal()
        var pending = try #require(document["pendingEvents"] as? [[String: Any]])
        #expect(document["schemaVersion"] as? Int == 8)
        #expect(pending.count == 1)
        let first = try #require(pending.first)
        var targets = try #require(first["targets"] as? [[String: Any]])
        let expiry = try #require(targets.compactMap { $0["teamsExpiresAt"] as? Double }.first)
        #expect(expiry > Date().timeIntervalSince1970 * 1_000)
        #expect(expiry <= identity.expiresAt.timeIntervalSince1970 * 1_000)
        if mode == "expired" || mode == "legacy" {
            targets[0]["teamsExpiresAt"] = mode == "expired" ? 1_000 : nil
            pending[0]["targets"] = targets
            document["pendingEvents"] = pending
            if mode == "legacy" { document["schemaVersion"] = 7 }
            try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: journal, options: .atomic)
        }

        let reopened = try model(copied, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache,
                                 loginRevision: mode == "other-login" ? UUID() : login)
        let probe = TeamsInferenceProbe()
        await reopened.registry.register(TeamsAppInferenceFixture(probe: probe))
        let resumedStore = try AutomationService(storeURL: journal)
        if mode == "revoked" { await reopened.disconnectTeamsIdentity() }
        if let unrelatedRoutine {
            await cache.setReadsUnavailable(true)
            await reopened.runAutomationScheduleTick(at: Date())
            #expect(try readJournal()["schemaVersion"] as? Int == 9)
            #expect((try readJournal()["pendingEvents"] as? [Any])?.count == 1)
            #expect(await resumedStore.history(automationID: routine.id).isEmpty)
            #expect(await resumedStore.history(automationID: unrelatedRoutine.id).map(\.status) == [.ok])
            await cache.setReadsUnavailable(false)
        }

        await reopened.runAutomationScheduleTick(at: Date())
        await reopened.runAutomationScheduleTick(at: Date())
        let shouldResume = ["authorized", "unavailable"].contains(mode)
        let history = await resumedStore.history(automationID: routine.id)
        #expect(history.count == (shouldResume ? 1 : 0))
        if shouldResume { #expect(history.first?.status == .ok) }
        let expectedCalls = (shouldResume ? 1 : 0) + (unrelatedRoutine == nil ? 0 : 1)
        #expect(await probe.calls() == expectedCalls)
        #expect(try readJournal()["schemaVersion"] as? Int == (expectedCalls > 0 ? 9 : 7))
        #expect((try readJournal()["pendingEvents"] as? [Any])?.isEmpty == true)
        try await credentials.remove(reference)
    }

    @Test func signedDeliveryCanBeRetriedAfterTheSavedTeamsLoginIsReady() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-ingress-restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Teams fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-ingress-restore.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-teams-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let cache = TeamsAppSessionCache(), login = UUID()
        let original = try model(root, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache, loginRevision: login)
        let port = try await unusedPort()
        await original.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port), resumeAfterRestart: true)
        try #require(original.hasCurrentTeamsIdentity)
        let originalIngress = try #require(original.automationIngress)
        let route = try await originalIngress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let journal = root.appending(path: "automations.json")
        let service = try AutomationService(storeURL: journal)
        let trigger = try TeamsAutomationTrigger(tenantID: tenant, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        let routine = try await service.save(.init(agentID: agent.id, name: "Restricted", prompt: "No real inference",
            trigger: .platform(.microsoftTeams(trigger))))
        let reopened = try model(root, browser: TeamsBrowserFixture(), credentials: credentials, sessionCache: cache, loginRevision: login)
        let probe = TeamsInferenceProbe(), gate = TeamsAppLaneGate()
        defer { Task { await gate.release() } }
        await reopened.registry.register(TeamsAppInferenceFixture(probe: probe))
        await cache.pauseNextRead(with: gate)
        let ingress = try #require(reopened.automationIngress)
        let request = try routineRequest(route: route, id: "during-restore")
        let bytesBefore = try Data(contentsOf: journal)
        #expect(await ingress.process(request).status == 503)
        let readDeadline = ContinuousClock.now + .seconds(5)
        while !(await gate.isEntered()), ContinuousClock.now < readDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.isEntered())
        #expect(await ingress.process(request).status == 503)
        #expect(try Data(contentsOf: journal) == bytesBefore)
        #expect(await probe.calls() == 0)

        await gate.release()
        let authDeadline = ContinuousClock.now + .seconds(5)
        while !reopened.hasCurrentTeamsIdentity, ContinuousClock.now < authDeadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(reopened.hasCurrentTeamsIdentity)
        #expect(await ingress.process(request).status == 200)
        #expect(await ingress.process(request).status == 401)
        await reopened.runAutomationScheduleTick(at: Date())
        #expect(await service.history(automationID: routine.id).map(\.status) == [.ok])
        #expect(await probe.calls() == 1)
        try await credentials.remove(reference)
    }

    @Test func disconnectWhileWaitingForAgentLanePreventsTheProviderHandoff() async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-lane-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Teams fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-link.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-teams-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser, credentials: credentials)
        let probe = TeamsInferenceProbe()
        await model.registry.register(TeamsAppInferenceFixture(probe: probe))
        await model.reloadWorkspaceData()
        let port = try await unusedPort()
        await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port))
        #expect(model.teamsIdentity != nil)
        let ingress = try #require(model.automationIngress)
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let trigger = try TeamsAutomationTrigger(tenantID: tenant, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        let routine = try await service.save(.init(agentID: agent.id, name: "Restricted", prompt: "No real inference", trigger: .platform(.microsoftTeams(trigger))))
        let gate = TeamsAppLaneGate()
        let blocker = Task {
            try await model.agentExecutionScheduler.withExclusiveAccess(agentID: agent.id, lane: .user) { await gate.hold() }
        }
        defer { blocker.cancel(); Task { await gate.release() } }
        let laneDeadline = ContinuousClock.now + .seconds(5)
        while !(await gate.isEntered()), ContinuousClock.now < laneDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.isEntered())
        let body = try JSONSerialization.data(withJSONObject: [
            "type": "message", "id": "lane-event", "channelId": "msteams", "text": "deploy now",
            "from": ["id": "29:user", "aadObjectId": "cccccccc-0000-0000-0000-000000000001"],
            "conversation": ["id": "19:conversation", "conversationType": "channel"],
            "channelData": ["tenant": ["id": tenant], "team": ["id": "19:team"], "channel": ["id": "19:channel"]]
        ], options: [.sortedKeys])
        let signature = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data("isolated-teams-secret".utf8)))
        let request = AutomationHTTPRequest(method: "POST", path: route.path, headers: ["content-type": "application/json",
            "authorization": "HMAC " + Data(signature).base64EncodedString()], body: body)
        #expect(await ingress.process(request).status == 200)
        let queuedDeadline = ContinuousClock.now + .seconds(8)
        while await model.agentExecutionScheduler.snapshot(agentID: agent.id).queuedCount == 0, ContinuousClock.now < queuedDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await model.agentExecutionScheduler.snapshot(agentID: agent.id).queuedCount == 1)
        await model.disconnectTeamsIdentity()
        await gate.release(); _ = try await blocker.value
        let finishDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < finishDeadline {
            if let status = await service.history(automationID: routine.id).first?.status, status != .running { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await service.history(automationID: routine.id).first?.status == .cancelled)
        #expect(await probe.calls() == 0)
        try await credentials.remove(reference)
    }

    @Test(arguments: ["direct-connected", "direct-revoked", "group-connected", "group-revoked"])
    func disconnectFencesReviewedSessionBeforeItsProviderCall(session: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-\(session)-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Teams fixture", providerID: "teams-fixture", modelID: "teams-fixture")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Fixture group", memberIDs: [agent.id])
        var conversation = Conversation(title: "Fixture conversation", providerID: agent.providerID, modelID: agent.modelID)
        conversation.agentBinding = .init(accountID: "filicon-account", agentID: agent.id)
        let conversationStore = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await conversationStore.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let trigger = try TeamsAutomationTrigger(tenantID: tenant, teamIDs: ["19:team"], channelIDs: ["19:channel"], messageContains: "deploy")
        let routine = try await service.save(.init(agentID: agent.id, name: "Restricted", prompt: "No real inference", trigger: .platform(.microsoftTeams(trigger))))
        let credentials = KeychainCredentialStore(service: "com.filicon.test.teams-link.\(UUID())")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-teams-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser, credentials: credentials)
        let probe = TeamsInferenceProbe()
        await model.registry.register(TeamsAppInferenceFixture(probe: probe))
        await model.reloadWorkspaceData()
        if session.hasPrefix("direct") {
            await model.bootstrap()
            await model.setAutomationRuntimeActive(false)
            var settings = model.settings; settings.scopeToAccount("filicon-account"); model.settings = settings
            model.accountState = .signedIn(.init(profile: try AccountProfile(id: "filicon-account"), expiresAt: Date().addingTimeInterval(3600)))
            try await model.loadAllMessages(for: conversation.id)
            let edit = try #require(model.beginRoutineDirectSessionEdit(routine))
            try #require(await model.saveRoutineDirectSession(edit, conversationID: conversation.id, memoryAccess: .none))
        } else {
            let edit = try #require(model.beginRoutineGroupSessionEdit(routine))
            try #require(await model.saveRoutineGroupSession(edit, groupID: group.id, memoryAccess: .none))
        }
        let port = try await unusedPort()
        await model.connectTeamsIdentity(tenantText: tenant, clientText: client, portText: String(port))
        #expect(model.teamsIdentity != nil)
        let ingress = try #require(model.automationIngress)
        let route = try await ingress.saveRoute(.init(name: "Teams", provider: .microsoftTeams, secretReference: "fixture"))
        let gate = TeamsAppLaneGate()
        let blocker = Task {
            try await model.agentExecutionScheduler.withExclusiveAccess(agentID: agent.id, lane: .user) { await gate.hold() }
        }
        defer { blocker.cancel(); Task { await gate.release() } }
        let laneDeadline = ContinuousClock.now + .seconds(5)
        while !(await gate.isEntered()), ContinuousClock.now < laneDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.isEntered())
        let body = try JSONSerialization.data(withJSONObject: [
            "type": "message", "id": "session-event", "channelId": "msteams", "text": "deploy now",
            "from": ["id": "29:user", "aadObjectId": "cccccccc-0000-0000-0000-000000000001"],
            "conversation": ["id": "19:conversation", "conversationType": "channel"],
            "channelData": ["tenant": ["id": tenant], "team": ["id": "19:team"], "channel": ["id": "19:channel"]]
        ], options: [.sortedKeys])
        let signature = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data("isolated-teams-secret".utf8)))
        let request = AutomationHTTPRequest(method: "POST", path: route.path, headers: ["content-type": "application/json",
            "authorization": "HMAC " + Data(signature).base64EncodedString()], body: body)
        #expect(await ingress.process(request).status == 200)
        let queuedDeadline = ContinuousClock.now + .seconds(8)
        while await model.agentExecutionScheduler.snapshot(agentID: agent.id).queuedCount == 0, ContinuousClock.now < queuedDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await model.agentExecutionScheduler.snapshot(agentID: agent.id).queuedCount == 1)
        if session.hasSuffix("revoked") { await model.disconnectTeamsIdentity() }
        await gate.release(); _ = try await blocker.value
        let finishDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < finishDeadline {
            if let status = await service.history(automationID: routine.id).first?.status, status != .running { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if session.hasSuffix("revoked") {
            #expect(await service.history(automationID: routine.id).first?.status == .cancelled)
            #expect(await probe.calls() == 0)
        } else {
            #expect(await service.history(automationID: routine.id).first?.status == .ok)
            #expect(await probe.calls() > 0)
        }
        try await credentials.remove(reference)
    }

    @Test(arguments: ["en", "zh-Hant"])
    func accountLinkSettingsRender(language: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-teams-app-ui-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = TeamsBrowserFixture(), model = try model(root, browser: browser)
        try await withUIRenderTurn(language: language) {
            let host = NSHostingView(rootView: Form { AutomationIngressSettingsView(initialProvider: .microsoftTeams) }
                .background(Color(nsColor: .windowBackgroundColor))
                .environmentObject(model).environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = .init(x: 0, y: 0, width: 690, height: 1050)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = true; window.backgroundColor = .windowBackgroundColor
            window.contentView = host; defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let directory = URL(fileURLWithPath: output, isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try png.write(to: directory.appending(path: "teams-link-\(language).png"))
            }
        }
    }
}
