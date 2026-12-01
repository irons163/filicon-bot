import Foundation
import Darwin
import CryptoKit
import Testing
@testable import FiliconAgents
import FiliconAppServices
import FiliconDomain
@testable import FiliconAutomations
@testable import Filicon

private actor WorkflowEventProbe: AgentWorkflowStepExecutor {
    private(set) var runIDs: [UUID] = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        runIDs.append(request.runID)
        return "completed"
    }
}

private struct ArchivedFixtureEventKey: Encodable { let connector: UUID; let externalID: String }
private struct ArchivedFixtureEventContent: Encodable { let kind: String; let payload: Data }

private func workflowEventSemaphoreSignaled(_ semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now()) == .success
}

private func workflowEventFileIsLocked(_ url: URL) -> Bool {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
    return errno == EWOULDBLOCK || errno == EAGAIN
}

private actor WorkflowEventGate: AgentWorkflowStepExecutor {
    private(set) var runIDs: [UUID] = []
    private var first: CheckedContinuation<Void, Never>?
    private var released = false
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        runIDs.append(request.runID)
        if runIDs.count == 1 && !released { await withCheckedContinuation { first = $0 } }
        return "completed"
    }
    func release() { released = true; first?.resume(); first = nil }
}

@Suite("Workflow authenticated event admission", .timeLimit(.minutes(1)))
@MainActor struct WorkflowEventAdmissionTests {
    @Test func actualEventIngressReadsRolledOverReceipts() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-segments-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let connector = UUID(), store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(connector.uuidString.lowercased()):push"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture", trigger: .event(trigger), steps: [.prompt("execute")]))
        let old = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "old-segment-delivery", payloadJSON: Data("{}".utf8))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func digest<T: Encodable>(_ value: T) throws -> String {
            SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
        }
        let oldKey = try digest(ArchivedFixtureEventKey(connector: connector, externalID: old.externalEventID))
        let oldDigest = try digest(ArchivedFixtureEventContent(kind: old.kind, payload: old.payloadJSON))
        let history = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: history)
        let persistence = AgentWorkflowRunPersistence(url: history, fileManager: .default, archiveThreshold: 4,
                                                       archiveSegmentBytes: 768)
        #expect(try persistence.enqueueEvent(key: oldKey, contentDigest: oldDigest, accountID: "local", trigger: trigger,
                                             targets: [], owner: owner.id))
        let prefix = String(oldKey.prefix(2))
        for index in 0..<14 {
            let key = prefix + String(format: "%062x", index)
            #expect(key != oldKey)
            #expect(try persistence.enqueueEvent(key: key, contentDigest: String(repeating: "b", count: 64),
                                                 accountID: "local", trigger: trigger, targets: [], owner: owner.id))
        }
        let persisted = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: history))
        #expect(persisted.receiptArchive?.segments?[prefix]?.isEmpty == false)
        let probe = WorkflowEventProbe(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.workflowService = WorkflowService(store: store, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(old))
        #expect(await probe.runIDs.isEmpty)
        let fresh = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "fresh-segment-delivery", payloadJSON: Data("{}".utf8))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(fresh))
        let deadline = ContinuousClock.now + .seconds(5)
        while await probe.runIDs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        model.workflowService = WorkflowService(store: store, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(old))
        #expect(await probe.runIDs.count == 1)
    }

    @Test func actualEventIngressRetainsDeduplicationAfterReceiptArchival() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-archive-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let connector = UUID(), store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(connector.uuidString.lowercased()):push"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture", trigger: .event(trigger), steps: [.prompt("execute")]))
        let old = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "old-delivery", payloadJSON: Data("{}".utf8))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func digest<T: Encodable>(_ value: T) throws -> String {
            SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
        }
        let oldKey = try digest(ArchivedFixtureEventKey(connector: connector, externalID: old.externalEventID))
        let oldDigest = try digest(ArchivedFixtureEventContent(kind: old.kind, payload: old.payloadJSON))
        var records: [String: [String: Any]] = [oldKey: ["sequence": 1, "contentDigest": oldDigest,
            "accountID": "local", "trigger": trigger, "pending": []]]
        for index in 1..<1_024 {
            let key = String(format: "%064x", index)
            #expect(key != oldKey)
            records[key] = ["sequence": index + 1, "contentDigest": String(repeating: "b", count: 64),
                            "accountID": "local", "trigger": trigger, "pending": []]
        }
        let history = root.appending(path: "runs.json")
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 3, "runs": [], "eventSequence": 1_024,
                                                     "events": records]).write(to: history)
        let probe = WorkflowEventProbe(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.workflowService = WorkflowService(store: store, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        let fresh = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "fresh-delivery", payloadJSON: Data("{}".utf8))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(fresh))
        let deadline = ContinuousClock.now + .seconds(5)
        while await probe.runIDs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        let persisted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: history)) as? [String: Any])
        #expect((persisted["events"] as? [String: Any])?[oldKey] == nil)
        #expect(persisted["receiptArchive"] != nil)
        #expect(await model.dispatchWorkflowAuthenticatedEvent(old))
        let conflict = AutomationEvent(connectorID: connector, kind: "push", externalEventID: old.externalEventID,
                                       payloadJSON: Data(#"{"different":true}"#.utf8))
        #expect(!(await model.dispatchWorkflowAuthenticatedEvent(conflict)))
        model.workflowService = WorkflowService(store: store, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(old))
        #expect(await probe.runIDs.count == 1)
    }

    @Test func unavailableAgentFailsOnlyItsOwnEventTarget() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-unavailable-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let connector = UUID(), store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(connector.uuidString.lowercased()):push"
        _ = try await store.create(.init(id: "unavailable", agentID: UUID(), name: "Unavailable", trigger: .event(trigger), steps: [.prompt("do not execute")]))
        _ = try await store.create(.init(id: "available", name: "Available", trigger: .event(trigger), steps: [.prompt("execute")]))
        let probe = WorkflowEventProbe(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        model.workflowService = service
        let event = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "one", payloadJSON: Data("{}".utf8))
        #expect(await model.ingestAutomationEvent(event))
        let deadline = ContinuousClock.now + .seconds(3)
        while (await service.runs()).filter({ $0.status.isTerminal }).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let runs = await service.runs()
        #expect(runs.first(where: { $0.workflowID == "unavailable" })?.status == .failed)
        #expect(runs.first(where: { $0.workflowID == "available" })?.status == .succeeded)
        #expect(await probe.runIDs.count == 1)
        #expect(await model.ingestAutomationEvent(event))
        #expect(await probe.runIDs.count == 1)
    }

    @Test func repeatedDeliveryDoesNotRunTheSameWorkflowTwice() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let connector = UUID(), store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let key = "connector:\(connector.uuidString.lowercased()):push"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture",
                                         trigger: .event(key), steps: [.prompt("handle the event")]))
        let probe = WorkflowEventProbe(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.workflowService = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        let event = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "delivery-1",
                                    payloadJSON: Data("{}".utf8))
        await model.ingestAutomationEvent(event)
        await model.ingestAutomationEvent(event)
        let deadline = ContinuousClock.now + .seconds(2)
        while await probe.runIDs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        let conflicting = AutomationEvent(connectorID: connector, kind: "push", externalEventID: "delivery-1",
                                          payloadJSON: Data(#"{"different":true}"#.utf8))
        #expect(!(await model.dispatchWorkflowAuthenticatedEvent(conflicting)))
        #expect(await probe.runIDs.count == 1)
    }

    @Test func signedWebhookReachesWorkflowAndDuplicateDeliveryIsIdempotent() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-webhook-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.workflow-event.\(UUID().uuidString)")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-workflow-event-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        let ingress = try #require(model.automationIngress)
        let route = AutomationIngressRoute(name: "Fixture", provider: .generic, secretReference: "fixture")
        _ = try await ingress.saveRoute(route)
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(route.id.uuidString.lowercased()):deploy"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture", trigger: .event(trigger),
                                         steps: [.prompt("handle verified delivery")]))
        let probe = WorkflowEventProbe()
        model.workflowService = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        let body = Data(#"{"kind":"deploy","externalEventID":"delivery-1","payload":{}}"#.utf8)
        func request(_ nonce: String, secret: String = "isolated-workflow-event-secret") -> AutomationHTTPRequest {
            let timestamp = Int64(Date().timeIntervalSince1970)
            return .init(method: "POST", path: route.path, headers: [
                "content-type": "application/json", "x-filicon-timestamp": String(timestamp), "x-filicon-nonce": nonce,
                "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                    secret: Data(secret.utf8), timestamp: timestamp, nonce: nonce, body: body)
            ], body: body)
        }
        #expect(await ingress.process(request("invalid", secret: "wrong")).status == 401)
        #expect(await probe.runIDs.isEmpty)
        #expect(await ingress.process(request("first")).status == 202)
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.runIDs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        #expect(await ingress.process(request("retry")).status == 202)
        #expect(await probe.runIDs.count == 1)
        try await credentials.remove(reference)
    }

    @Test func actualWebhookCannotQueueWorkflowAfterItsRouteIsRevoked() async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-route-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.workflow-event.\(UUID().uuidString)")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-workflow-event-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        let ingress = try #require(model.automationIngress)
        let route = AutomationIngressRoute(name: "Fixture", provider: .generic, secretReference: "fixture")
        _ = try await ingress.saveRoute(route)
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(route.id.uuidString.lowercased()):deploy"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture", trigger: .event(trigger), steps: [.prompt("handle")]))
        let history = root.appending(path: "runs.json"), probe = WorkflowEventProbe()
        model.workflowService = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let lock = Task.detached {
            try AgentWorkflowSafePersistence.withStoreLock(history, fileManager: .default) {
                entered.signal()
                guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
            }
        }
        var acquired = false
        for _ in 0..<300 {
            if workflowEventSemaphoreSignaled(entered) { acquired = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(acquired)
        let nonce = "route-race", timestamp = Int64(Date().timeIntervalSince1970)
        let body = Data(#"{"kind":"deploy","externalEventID":"route-race","payload":{}}"#.utf8)
        let request = AutomationHTTPRequest(method: "POST", path: route.path, headers: [
            "content-type": "application/json", "x-filicon-timestamp": String(timestamp), "x-filicon-nonce": nonce,
            "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                secret: Data("isolated-workflow-event-secret".utf8), timestamp: timestamp, nonce: nonce, body: body)
        ], body: body)
        let nonceKey = "\(route.id.uuidString.lowercased()):\(nonce)"
        let hash = SHA256.hash(data: Data(nonceKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let nonceFile = root.appending(path: ".automation-ingress.json.nonce-\(hash.prefix(2)).lock")
        let pending = Task { await ingress.process(request) }
        var handedOff = false
        for _ in 0..<300 {
            if workflowEventFileIsLocked(nonceFile) { handedOff = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(handedOff)
        try await ingress.removeRoute(id: route.id)
        release.signal()
        try await lock.value
        #expect(await pending.value.status == 503)
        #expect(await probe.runIDs.isEmpty)
        #expect((await model.workflowService?.runs())?.isEmpty == true)
        try await credentials.remove(reference)
    }

    @Test(arguments: ["unchanged", "remove-add", "disable", "session-aba", "account-aba",
                      "restart", "restart-account", "restart-route", "restart-session"])
    func queuedWorkflowRechecksWebhookRouteBeforeStarting(mutation: String) async throws {
        let root = TestScratch.directory.appending(path: "workflow-queued-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.workflow-event.\(UUID().uuidString)")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.fixture"))
        try await credentials.set("isolated-workflow-event-secret", for: reference)
        defer { Task { try? await credentials.remove(reference) } }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Synthetic", instructions: "private persona fixture")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        let reboot = mutation.hasPrefix("restart")
        let capturesAccount = reboot || mutation == "account-aba"
        if capturesAccount { await model.bootstrap() }
        let ingress = try #require(model.automationIngress)
        let route = AutomationIngressRoute(name: "Fixture", provider: .generic, secretReference: "fixture")
        _ = try await ingress.saveRoute(route)
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(route.id.uuidString.lowercased()):deploy"
        _ = try await store.create(.init(id: "event-fixture", agentID: agent.id, name: "Event fixture", trigger: .event(trigger), steps: [.prompt("handle")]))
        let probe = WorkflowEventGate()
        defer { Task { await probe.release() } }
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        model.workflowService = service
        func request(_ id: String, nonce suppliedNonce: String? = nil) -> AutomationHTTPRequest {
            let nonce = suppliedNonce ?? id
            let timestamp = Int64(Date().timeIntervalSince1970)
            let body = Data("{\"kind\":\"deploy\",\"externalEventID\":\"\(id)\",\"payload\":{}}".utf8)
            return .init(method: "POST", path: route.path, headers: [
                "content-type": "application/json", "x-filicon-timestamp": String(timestamp), "x-filicon-nonce": nonce,
                "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                    secret: Data("isolated-workflow-event-secret".utf8), timestamp: timestamp, nonce: nonce, body: body)
            ], body: body)
        }
        #expect(await ingress.process(request("first")).status == 202)
        let firstDeadline = ContinuousClock.now + .seconds(3)
        while await probe.runIDs.isEmpty, ContinuousClock.now < firstDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        #expect(await ingress.process(request("second")).status == 202)
        let historyBytes = try Data(contentsOf: root.appending(path: "runs.json"))
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let journal = try decoder.decode(AgentWorkflowRunDocument.self, from: historyBytes)
        #expect(journal.schemaVersion == (capturesAccount ? 8 : 7))
        let pendingEntry = try #require(journal.events?.first { !$0.value.pending.isEmpty })
        let metadata = try #require(pendingEntry.value.recovery)
        if mutation == "account-aba" {
            let account = WorkflowRecoveryAccountAuthority(url: root.appending(path: "workflow-recovery-account.json"))
            let revision = try #require(metadata.accountRevision)
            try account.commit(revision: revision, expiresAt: nil) {}
            try account.revoke()
            let observation = try account.observe()
            let replacement = try account.activate(accountID: "local", loginRevision: nil, after: observation)
            #expect(replacement != revision)
            #expect(throws: CancellationError.self) { try account.commit(revision: revision, expiresAt: nil) {} }
        }
        let pendingTarget = try #require(pendingEntry.value.pending.first)
        let session = try #require(pendingTarget.recoverySession)
        let sessions = try WorkflowDirectSessionBindingStore(url: root.appending(path: "workflow-direct-sessions.json"))
        try sessions.commitRecoveryIdentities([session]) {}
        let persona = try #require(pendingTarget.recoveryPersona)
        #expect(persona.agentID == agent.id)
        let reopenedAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let restoredPersona = try await reopenedAgents.restoreQueuedRecoveryIdentity(persona)
        try restoredPersona.check()
        #expect(!String(decoding: historyBytes, as: UTF8.self).contains("private persona fixture"))
        let source = try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self, from: metadata.source)
        var recoveryChecked = false
        try ingress.admissionAuthority.commitRecoveredRoute(source, trustedReceiptKey: pendingEntry.key,
            trustedReceiptContent: pendingEntry.value.contentDigest) { recoveryChecked = true }
        #expect(recoveryChecked)
        #expect(!String(decoding: historyBytes, as: UTF8.self).contains("isolated-workflow-event-secret"))
        #expect(!String(decoding: historyBytes, as: UTF8.self).contains("keychain:fixture"))
        if reboot {
            let copied = root.appending(path: "reopened")
            try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
            // Transfer only the synthetic durable data. Owner locks belong to
            // the old process and are deliberately absent from the new root.
            for name in ["runs.json", "workflows.json", "automation-ingress.json", "workflow-direct-sessions.json",
                         "workflow-recovery-account.json", "agents.json"] {
                try FileManager.default.copyItem(at: root.appending(path: name), to: copied.appending(path: name))
            }
            await probe.release()
            let firstRunID = try #require(await probe.runIDs.first)
            let renewed = AppModel(applicationSupportRoot: copied, bootstrapImmediately: false, credentialStoreOverride: credentials)
            let renewedIngress = try #require(renewed.automationIngress)
            let renewedDefinitions = try AgentWorkflowStore(persistenceURL: copied.appending(path: "workflows.json"))
            let reopenedProbe = WorkflowEventProbe()
            let runtime = try AgentWorkflowRuntime(executor: reopenedProbe, historyURL: copied.appending(path: "runs.json"),
                preserveRecoverableEvents: true, requireRecoveryAccountRevision: true)
            let reopenedService = WorkflowService(store: renewedDefinitions, runtime: runtime, recoverWebhookEvents: true)
            renewed.workflowService = reopenedService
            if mutation == "restart-account" {
                try WorkflowRecoveryAccountAuthority(url: copied.appending(path: "workflow-recovery-account.json")).revoke()
            }
            if mutation == "restart-route" {
                var disabled = route
                disabled.enabled = false
                let latest = try #require(await renewedIngress.routeSnapshots().first)
                _ = try await renewedIngress.replaceRoute(disabled, expecting: latest)
            }
            if mutation == "restart-session" {
                let reopenedSessions = try WorkflowDirectSessionBindingStore(url: copied.appending(path: "workflow-direct-sessions.json"))
                let definition = try #require(await renewedDefinitions.get(pendingTarget.workflowID))
                var conversation = Conversation()
                conversation.agentBinding = .init(accountID: "local", agentID: agent.id)
                let transient = try WorkflowDirectSessionBinding(workflow: definition, references: [], accountID: "local",
                                                                 conversation: conversation, profile: agent)
                let lease = try AgentWorkflowExecutionScope().capture()
                try await reopenedSessions.save(transient, replacing: nil, lease: lease)
                try await reopenedSessions.revoke(transient, lease: lease)
            }
            await renewed.bootstrap()
            await renewed.reconcileAbandonedWorkflowEvents()
            let deadline = ContinuousClock.now + .seconds(5)
            while await !reopenedService.runs().contains(where: { $0.id == pendingTarget.runID && $0.status.isTerminal }),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let history = await reopenedService.runs()
            #expect(history.first { $0.id == firstRunID }?.status == .failed)
            #expect(history.first { $0.id == pendingTarget.runID }?.status == (mutation == "restart" ? .succeeded : .cancelled))
            #expect(await reopenedProbe.runIDs == (mutation == "restart" ? [pendingTarget.runID] : []))
            if mutation == "restart" {
                let reusedNonce = await renewedIngress.process(request("second"))
                #expect(reusedNonce.status == 401)
                let redelivery = await renewedIngress.process(request("second", nonce: "retry-second"))
                #expect(redelivery.status == 202)
                #expect(await reopenedProbe.runIDs == [pendingTarget.runID])
            }
            try await credentials.remove(reference)
            return
        }
        if mutation == "remove-add" { try await ingress.removeRoute(id: route.id); _ = try await ingress.saveRoute(route) }
        if mutation == "disable" {
            var disabled = route; disabled.enabled = false
            let snapshot = try #require(await ingress.routeSnapshots().first)
            _ = try await ingress.replaceRoute(disabled, expecting: snapshot)
        }
        if mutation == "session-aba" {
            let workflow = try #require(await store.get("event-fixture"))
            var conversation = Conversation()
            conversation.agentBinding = .init(accountID: "local", agentID: agent.id)
            let temporary = try WorkflowDirectSessionBinding(workflow: workflow, references: [], accountID: "local",
                                                             conversation: conversation, profile: agent)
            let lease = try AgentWorkflowExecutionScope().capture()
            try await sessions.save(temporary, replacing: nil, lease: lease)
            try await sessions.revoke(temporary, lease: lease)
            #expect(throws: WorkflowDirectSessionError.reviewRequired) {
                try sessions.commitRecoveryIdentities([session]) { Issue.record("Old session recovered") }
            }
        }
        if mutation == "remove-add" || mutation == "disable" {
            #expect(throws: AutomationIngressError.invalidRoute) {
                try ingress.admissionAuthority.commitRecoveredRoute(source, trustedReceiptKey: pendingEntry.key,
                    trustedReceiptContent: pendingEntry.value.contentDigest) { Issue.record("Revoked source recovered") }
            }
        }
        await probe.release()
        let deadline = ContinuousClock.now + .seconds(6)
        while (await service.runs()).filter({ $0.status.isTerminal }).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let runs = await service.runs()
        #expect(runs.count == 2)
        if mutation == "unchanged" {
            #expect(await probe.runIDs.count == 2)
            #expect(runs.allSatisfy { $0.status == .succeeded })
        } else {
            #expect(await probe.runIDs.count == 1)
            #expect(runs.contains { $0.status == .cancelled })
            #expect(runs.contains { $0.status == .succeeded })
        }
        try await credentials.remove(reference)
    }

    @Test(arguments: [false, true])
    func aBusyWorkflowQueuesAnotherEventAndAccountSwitchRevokesIt(switchAccount: Bool) async throws {
        let root = TestScratch.directory.appending(path: "workflow-event-queue-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let connector = UUID(), store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let trigger = "connector:\(connector.uuidString.lowercased()):push"
        _ = try await store.create(.init(id: "event-fixture", name: "Event fixture", trigger: .event(trigger),
                                         steps: [.prompt("handle event")]))
        let probe = WorkflowEventGate(), model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        model.workflowService = service
        func event(_ id: String) -> AutomationEvent {
            .init(connectorID: connector, kind: "push", externalEventID: id, payloadJSON: Data("{}".utf8))
        }
        #expect(await model.dispatchWorkflowAuthenticatedEvent(event("first")))
        let firstDeadline = ContinuousClock.now + .seconds(3)
        while await probe.runIDs.isEmpty, ContinuousClock.now < firstDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.runIDs.count == 1)
        #expect(await model.dispatchWorkflowAuthenticatedEvent(event("second")))
        #expect(await model.dispatchWorkflowAuthenticatedEvent(event("second")))
        #expect(await probe.runIDs.count == 1)
        if switchAccount { await model.cancelAutoReviewApprovals(nextAccountID: "another") }
        await probe.release()
        let deadline = ContinuousClock.now + .seconds(5)
        while (await service.runs()).filter({ $0.status.isTerminal }).count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let runs = await service.runs()
        #expect(runs.count == 2)
        if switchAccount {
            #expect(await probe.runIDs.count == 1)
            #expect(runs.allSatisfy { $0.status == .cancelled })
        } else {
            #expect(await probe.runIDs.count == 2)
            #expect(runs.allSatisfy { $0.status == .succeeded })
        }
    }
}
