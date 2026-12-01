import CustomDump
import Foundation
import Testing
import CryptoKit
import FiliconAppServices
import FiliconDomain
@testable import FiliconAutomations

private let admissionDate = Date(timeIntervalSince1970: 1_800_000_000)
private let admissionSecret = Data("isolated-ingress-fixture".utf8)

private struct AdmissionSecrets: AutomationIngressSecretProvider {
    func secret(for reference: String) async throws -> Data { admissionSecret }
}

/// A handshake, not a timed sleep: only the first caller is suspended.
private actor AdmissionGate {
    private var entered = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard !entered else { return }
        entered = true
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
            entryWaiters.forEach { $0.resume() }
            entryWaiters.removeAll()
        }
    }
    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
}

private struct GatedAdmissionSecrets: AutomationIngressSecretProvider {
    let gate: AdmissionGate
    func secret(for reference: String) async throws -> Data {
        await gate.enter()
        return admissionSecret
    }
}

private actor AdmissionSink {
    private(set) var calls = 0
    private var remainingRejections: Int
    init(rejections: Int = 0) { remainingRejections = rejections }
    func accept(_ event: AutomationEvent) -> Bool {
        calls += 1
        guard remainingRejections > 0 else { return true }
        remainingRejections -= 1
        return false
    }
}

private final class AdmissionAuthorityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AutomationIngressAuthority?
    func set(_ authority: AutomationIngressAuthority) { lock.withLock { value = authority } }
    func get() -> AutomationIngressAuthority? { lock.withLock { value } }
}

private final class RouteCommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    private var armed: Bool
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    init(armed: Bool = true) { self.armed = armed }
    func arm() { lock.withLock { armed = true } }
    func commit(_ operation: () throws -> Void) throws {
        let wait = lock.withLock { if !armed || used { return false }; used = true; return true }
        if wait {
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
        }
        try operation()
    }
    func hasEntered() -> Bool { entered.wait(timeout: .now()) == .success }
}

private actor CredentialCleanupProbe {
    private(set) var calls: [String] = []
    private var failures: Int
    init(failures: Int = 0) { self.failures = failures }
    func remove(_ reference: String) throws {
        calls.append(reference)
        if failures > 0 { failures -= 1; throw AutomationIngressError.persistence("fixture cleanup failure") }
    }
}

private final class AdmissionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = admissionDate
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private struct UnusedAdmissionExecutor: AutomationExecutor {
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        Issue.record("Admission tests must not execute a routine or model")
        return .init(detail: "Unexpected execution")
    }
}

private actor DurableAdmissionExecutor: AutomationExecutor {
    private var count = 0
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        count += 1; return .init(detail: "No inference or external effects")
    }
    func executions() -> Int { count }
}

private actor RouteAwareAdmissionExecutor: AutomationExecutor {
    private let box: AdmissionAuthorityBox
    private let gate: RouteCommitGate?
    private var seen: [String] = []
    init(box: AdmissionAuthorityBox, gate: RouteCommitGate? = nil) { self.box = box; self.gate = gate }
    func eventScope() async throws -> AutomationEventScope {
        guard let authority = box.get() else { throw CancellationError() }
        return .init(accountID: "local", ingressAuthority: authority, commit: { [gate] operation in
            if let gate { try gate.commit(operation) } else { try operation() }
        })
    }
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        seen.append(contentsOf: events.map(\.externalEventID)); return .init(detail: "Isolated fixture")
    }
    func eventIDs() -> [String] { seen }
}

@Suite("Ingress admission and safe retries", .timeLimit(.minutes(1)))
struct IngressAdmissionTests {
    private let connector = UUID(uuidString: "00000000-0000-0000-0000-000000000051")!
    private let otherConnector = UUID(uuidString: "00000000-0000-0000-0000-000000000052")!
    private var route: AutomationIngressRoute {
        .init(id: connector, name: "Admission fixture", provider: .generic, secretReference: "fixture")
    }
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "filicon-admission-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func controller(_ root: URL, secrets: any AutomationIngressSecretProvider = AdmissionSecrets(),
                            clock: AdmissionClock = .init(), sink: @escaping AutomationIngressController.EventSink) throws -> AutomationIngressController {
        try .init(stateURL: root.appending(path: "state.json"), auditURL: root.appending(path: "audit.json"),
                  secrets: secrets, now: { clock.now() }, sink: sink)
    }
    private func replace(_ value: AutomationIngressRoute, on controller: AutomationIngressController) async throws {
        let snapshot = try #require(try await controller.routeSnapshots().first { $0.route.id == value.id })
        try await controller.replaceRoute(value, expecting: snapshot)
    }
    private func request(nonce: String = "delivery", date: Date = admissionDate) -> AutomationHTTPRequest {
        let body = Data(#"{"kind":"deploy","externalEventID":"event-1","payload":{}}"#.utf8)
        let timestamp = Int64(date.timeIntervalSince1970)
        return .init(method: "POST", path: route.path, headers: [
            "content-type": "application/json", "x-filicon-timestamp": String(timestamp),
            "x-filicon-nonce": nonce,
            "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                secret: admissionSecret, timestamp: timestamp, nonce: nonce, body: body)
        ], body: body)
    }
    private func event(_ id: String, connector: UUID? = nil) -> AutomationEvent {
        .init(connectorID: connector ?? self.connector, kind: "deploy", externalEventID: id,
              payloadJSON: Data("{}".utf8), occurredAt: admissionDate)
    }

    @Test func peerCannotReplayAnAcceptedNonceOrEraseItsMarker() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink(), first = try controller(root) { await sink.accept($0) }
        try await first.saveRoute(route)
        let peer = try controller(root) { await sink.accept($0) }
        #expect(await first.process(request()).status == 202)
        #expect(await peer.process(request()).status == 401)
        let other = AutomationIngressRoute(id: otherConnector, name: "Other", provider: .generic, secretReference: "fixture")
        try await peer.saveRoute(other)
        let reopened = try controller(root) { await sink.accept($0) }
        #expect(await reopened.process(request()).status == 401)
        #expect(await sink.calls == 1)
    }

    @Test func peerRouteRevokeAndRestoreInvalidatesRequestWaitingForSecrets() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink()
        let first = try controller(root, secrets: GatedAdmissionSecrets(gate: gate)) { await sink.accept($0) }
        try await first.saveRoute(route)
        let peer = try controller(root) { await sink.accept($0) }
        let work = Task { await first.process(request()) }
        await gate.waitUntilEntered()
        try await peer.removeRoute(id: route.id)
        try await peer.saveRoute(route)
        await gate.release()
        #expect(await work.value.status == 404)
        #expect(await sink.calls == 0)
    }

    @Test func staleControllerCannotOverwriteOrResurrectAChangedRoute() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        var newer = route; newer.name = "Updated by peer"
        try await replace(newer, on: first)
        var stale = route; stale.secretReference = "stale-secret"
        await #expect(throws: (any Error).self) { try await peer.saveRoute(stale) }
        let check = try controller(root) { _ in true }
        #expect(await check.routes() == [newer])
        try await first.removeRoute(id: route.id)
        await #expect(throws: (any Error).self) { try await peer.saveRoute(stale) }
        let reopened = try controller(root) { _ in true }
        #expect(await reopened.routes().isEmpty)
    }

    @Test func staleControllerCannotDeleteARouteAfterPeerRecreatesIt() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        try await first.removeRoute(id: route.id)
        try await first.saveRoute(route)
        await #expect(throws: (any Error).self) { try await peer.removeRoute(id: route.id) }
        let reopened = try controller(root) { _ in true }
        #expect(await reopened.routes() == [route])
    }

    @Test func capturedRouteSnapshotCannotDeleteAfterARefreshObservesRecreation() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        let old = try #require(try await first.routeSnapshots().first)
        try await peer.removeRoute(id: route.id)
        try await peer.saveRoute(route)
        let refreshed = try #require(try await first.routeSnapshots().first)
        #expect(old.version != refreshed.version)
        await #expect(throws: AutomationIngressError.staleRoute) { try await first.removeRoute(old) }
        let current = try await first.routeSnapshots()
        #expect(current.map(\.route) == [route])
        try await first.removeRoute(refreshed)
        #expect(try await first.routeSnapshots().isEmpty)
    }

    @Test func capturedRouteSnapshotCannotOverwriteAnEditAfterARefresh() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        let old = try #require(try await first.routeSnapshots().first)
        var changed = route; changed.name = "New name"
        try await replace(changed, on: peer)
        let fresh = try #require(try await first.routeSnapshots().first)
        var stale = route; stale.secretReference = "old-secret"
        await #expect(throws: AutomationIngressError.staleRoute) { try await first.replaceRoute(stale, expecting: old) }
        #expect(try await first.routeSnapshots().first?.route == changed)
        stale = changed; stale.secretReference = "new-secret"
        try await first.replaceRoute(stale, expecting: fresh)
        #expect(try await first.routeSnapshots().first?.route == stale)
    }

    @Test func aRemovedRouteSecretCannotBeReusedBeforeCredentialCleanup() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let snapshot = try #require(try await first.routeSnapshots().first)
        try await first.removeRouteAndRetireSecret(snapshot)
        let peer = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
    }

    @Test func retiredSecretRemainsUnavailableDuringAndAfterCleanup() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let snapshot = try #require(try await first.routeSnapshots().first)
        try await first.removeRouteAndRetireSecret(snapshot)
        let gate = AdmissionGate(), probe = CredentialCleanupProbe()
        let cleanup = Task { try await first.cleanupRetiredSecrets { reference in await gate.enter(); try await probe.remove(reference) } }
        await gate.waitUntilEntered()
        let peer = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
        await gate.release(); try await cleanup.value
        let reopened = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await reopened.saveRoute(route) }
        try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == [route.secretReference])
        var replacement = route; replacement.secretReference = "new-isolated-secret"
        try await reopened.saveRoute(replacement)
        #expect(try await reopened.routeSnapshots().first?.route == replacement)
    }

    @Test func sharedSecretIsOnlyRetiredWhenItsLastRouteIsRemoved() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let other = AutomationIngressRoute(id: otherConnector, name: "Shared", provider: .generic, secretReference: route.secretReference)
        try await first.saveRoute(other)
        let initial = try await first.routeSnapshots()
        try await first.removeRouteAndRetireSecret(try #require(initial.first { $0.route.id == route.id }))
        let probe = CredentialCleanupProbe()
        try await first.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        let second = try controller(root) { _ in true }
        let survivor = try #require(try await second.routeSnapshots().first)
        #expect(survivor.route == other)
        try await second.removeRouteAndRetireSecret(survivor)
        try await second.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == [route.secretReference])
    }

    @Test func failedCredentialCleanupIsRetriedAfterReopening() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        try await first.removeRouteAndRetireSecret(try #require(try await first.routeSnapshots().first))
        let probe = CredentialCleanupProbe(failures: 1)
        await #expect(throws: (any Error).self) { try await first.cleanupRetiredSecrets { try await probe.remove($0) } }
        let reopened = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await reopened.saveRoute(route) }
        try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == [route.secretReference, route.secretReference])
    }

    @Test func cleanupOfFailedRouteCreationCannotRetireAnActiveSecret() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.retireUnreferencedSecret(route.secretReference) }
        let probe = CredentialCleanupProbe()
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        #expect(try await peer.routeSnapshots().map(\.route) == [route])
    }

    @Test func corruptedCleanupRecordNeverDeletesAnActiveCredential() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let file = root.appending(path: "state.json")
        var payload = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        payload["retiredSecretReferences"] = [route.secretReference]
        payload["pendingSecretDeletions"] = [route.secretReference]
        try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        let reopened = try controller(root) { _ in true }, probe = CredentialCleanupProbe()
        await #expect(throws: AutomationIngressError.retiredSecret) {
            try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        }
        #expect(await probe.calls.isEmpty)
        #expect(try await reopened.routeSnapshots().map(\.route) == [route])
    }

    @Test func retiredCredentialCleanupUsesTheActualIsolatedKeychain() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.ingress.\(UUID().uuidString)")
        let ref = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.\(route.secretReference)"))
        try await credentials.set("isolated-fixture-secret", for: ref)
        do {
            let first = try controller(root) { _ in true }
            try await first.saveRoute(route)
            try await first.removeRouteAndRetireSecret(try #require(try await first.routeSnapshots().first))
            let peer = try controller(root) { _ in true }
            await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
            #expect(await credentials.contains(ref))
            try await peer.cleanupRetiredSecrets { reference in
                try await credentials.remove(CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.\(reference)")))
            }
            #expect(!(await credentials.contains(ref)))
            await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
        } catch {
            try? await credentials.remove(ref)
            throw error
        }
        try await credentials.remove(ref)
    }

    @Test func interruptedCredentialCreationIsRecoveredAfterReopening() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.ingress-create.\(UUID().uuidString)")
        let ref = CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.\(route.secretReference)"))
        do {
            do {
                let first = try controller(root) { _ in true }
                let lease = try await first.beginRouteCreation(route)
                try await credentials.set("isolated-fixture-secret", for: ref)
                let stored = try String(contentsOf: root.appending(path: "state.json"), encoding: .utf8)
                #expect(!stored.contains("isolated-fixture-secret"))
                withExtendedLifetime(lease) {}
            }
            let reopened = try controller(root) { _ in true }
            try await reopened.cleanupRetiredSecrets { reference in
                try await credentials.remove(CredentialRef(providerID: ProviderID(rawValue: "automation.ingress.\(reference)")))
            }
            #expect(!(await credentials.contains(ref)), "A credential left before route publication needs crash recovery.")
        } catch {
            try? await credentials.remove(ref); throw error
        }
        try await credentials.remove(ref)
    }

    @Test func anotherControllerCannotCleanOrReuseALiveCreation() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        let lease = try await first.beginRouteCreation(route)
        let peer = try controller(root) { _ in true }, probe = CredentialCleanupProbe()
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        await #expect(throws: AutomationIngressError.staleRoute) { try await peer.saveRoute(route) }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.retireUnreferencedSecret(route.secretReference) }
        try await first.publishCreatedRoute(lease)
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        #expect(try await peer.routeSnapshots().map(\.route) == [route])
    }

    @Test(arguments: [true, false])
    func firstRouteCanBePublishedOrCancelledWhenStateFileIsNew(publish: Bool) async throws {
        // On macOS Foundation can rewrite /private/tmp as /tmp after the file is written.
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "filicon-first-ingress-route-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        let lease = try await first.beginRouteCreation(route)
        if publish {
            try await first.publishCreatedRoute(lease)
        } else {
            try await first.cancelRouteCreation(lease)
        }
        let reopened = try controller(root) { _ in true }
        #expect(try await reopened.routeSnapshots().map(\.route) == (publish ? [route] : []))
        let probe = CredentialCleanupProbe()
        try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == (publish ? [] : [route.secretReference]))
    }

    @Test func publishedCreationIsNotCleanedAfterItsLeaseEnds() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        do {
            let first = try controller(root) { _ in true }
            let lease = try await first.beginRouteCreation(route)
            try await first.publishCreatedRoute(lease)
        }
        let reopened = try controller(root) { _ in true }, probe = CredentialCleanupProbe()
        try await reopened.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        #expect(try await reopened.routeSnapshots().map(\.route) == [route])
    }

    @Test func liveCreationReservesBothRouteIDAndCredentialReference() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }, peer = try controller(root) { _ in true }
        let lease = try await first.beginRouteCreation(route)
        var sameID = route; sameID.secretReference = "different-secret"
        let sameReference = AutomationIngressRoute(id: otherConnector, name: "Other", provider: .generic, secretReference: route.secretReference)
        await #expect(throws: AutomationIngressError.staleRoute) { try await peer.beginRouteCreation(sameID) }
        await #expect(throws: AutomationIngressError.staleRoute) { try await peer.beginRouteCreation(sameReference) }
        await #expect(throws: AutomationIngressError.staleRoute) { try await peer.saveRoute(sameReference) }
        try await first.publishCreatedRoute(lease)
        #expect(try await peer.routeSnapshots().map(\.route) == [route])
    }

    @Test func cancelledCredentialCreationRemainsRetryableAfterCleanupFailure() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        let lease = try await first.beginRouteCreation(route)
        try await first.cancelRouteCreation(lease)
        let probe = CredentialCleanupProbe(failures: 1)
        await #expect(throws: (any Error).self) { try await first.cleanupRetiredSecrets { try await probe.remove($0) } }
        let peer = try controller(root) { _ in true }
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == [route.secretReference, route.secretReference])
        await #expect(throws: AutomationIngressError.staleRoute) { try await first.publishCreatedRoute(lease) }
        #expect(try await peer.routeSnapshots().isEmpty)
    }

    @Test func creationRecoveryWaitsForAnIndependentProcessToExit() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        let original = try await first.beginRouteCreation(route)
        let file = root.appending(path: "state.json")
        var payload = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let entries = try #require(payload["pendingRouteCreations"] as? [String: [String: Any]])
        var pending = try #require(entries.values.first)
        let owner = UUID(), directory = root.appending(path: ".state.json.sessions")
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import fcntl,os,sys; fd=os.open(sys.argv[1],os.O_CREAT|os.O_RDWR,0o600); fcntl.flock(fd,fcntl.LOCK_EX); print('ready',flush=True); sys.stdin.readline(); os.close(fd)", directory.appending(path: "\(owner.uuidString).lock").path]
        child.standardInput = input; child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let ready = try #require(try output.fileHandleForReading.read(upToCount: 6))
        #expect(String(decoding: ready, as: UTF8.self) == "ready\n")
        pending["ownerID"] = owner.uuidString
        payload["pendingRouteCreations"] = [owner.uuidString: pending]
        try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        let peer = try controller(root) { _ in true }, probe = CredentialCleanupProbe()
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls.isEmpty)
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        try input.fileHandleForWriting.close(); child.waitUntilExit()
        #expect(child.terminationStatus == 0)
        try await peer.cleanupRetiredSecrets { try await probe.remove($0) }
        #expect(await probe.calls == [route.secretReference])
        await #expect(throws: AutomationIngressError.retiredSecret) { try await peer.saveRoute(route) }
        withExtendedLifetime(original) {}
    }

    @Test func duplicateCreationRecordsNeverDeleteAReferencedCredential() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        let lease = try await first.beginRouteCreation(route)
        let file = root.appending(path: "state.json")
        var payload = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var entries = try #require(payload["pendingRouteCreations"] as? [String: [String: Any]])
        var duplicate = try #require(entries.values.first)
        let owner = UUID(); duplicate["ownerID"] = owner.uuidString; entries[owner.uuidString] = duplicate
        payload["pendingRouteCreations"] = entries
        try JSONSerialization.data(withJSONObject: payload).write(to: file, options: .atomic)
        let peer = try controller(root) { _ in true }, probe = CredentialCleanupProbe()
        await #expect(throws: AutomationIngressError.staleRoute) { try await peer.cleanupRetiredSecrets { try await probe.remove($0) } }
        #expect(await probe.calls.isEmpty)
        withExtendedLifetime(lease) {}
    }

    @Test func peerCannotEnterSameNonceWhileTheFirstSinkIsSuspended() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink()
        let first = try controller(root) { event in await gate.enter(); return await sink.accept(event) }
        try await first.saveRoute(route)
        let peer = try controller(root) { await sink.accept($0) }
        let work = Task { await first.process(request()) }
        await gate.waitUntilEntered()
        let duplicate = await peer.process(request())
        await gate.release()
        #expect(duplicate.status == 401)
        #expect(await work.value.status == 202)
        #expect(await sink.calls == 1)
    }

    @Test func anotherProcessNonceLockIsReleasedOnExit() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink(), ingress = try controller(root) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        let key = "\(route.id.uuidString.lowercased()):delivery"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let path = root.appending(path: ".state.json.nonce-\(hash.prefix(2)).lock")
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import fcntl,os,sys; fd=os.open(sys.argv[1],os.O_CREAT|os.O_RDWR,0o600); fcntl.flock(fd,fcntl.LOCK_EX); print('ready',flush=True); sys.stdin.readline(); os.close(fd)", path.path]
        child.standardInput = input; child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        let ready = try #require(try output.fileHandleForReading.read(upToCount: 6))
        #expect(String(decoding: ready, as: UTF8.self) == "ready\n")
        #expect(await ingress.process(request()).status == 503)
        #expect(await sink.calls == 0)
        try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
        try input.fileHandleForWriting.close(); child.waitUntilExit()
        #expect(child.terminationStatus == 0)
        #expect(await ingress.process(request()).status == 202)
        #expect(await sink.calls == 1)
    }

    @Test func independentControllersPreserveAuditEntries() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try controller(root) { _ in true }
        try await first.saveRoute(route)
        let peer = try controller(root) { _ in true }
        #expect(await first.process(request(nonce: "one")).status == 202)
        #expect(await peer.process(request(nonce: "two")).status == 202)
        let reopened = try controller(root) { _ in true }
        let accepted = await reopened.audits().filter { $0.disposition == .accepted }
        #expect(accepted.count == 2)
    }

    @Test func durableHandoffRejectsAnotherLiveProcessBeforeEnqueue() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let executor = DurableAdmissionExecutor()
        let routine = try await service.save(.init(agentID: UUID(), name: "Webhook", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let gate = AdmissionGate(), state = root.appending(path: "state.json"), audit = root.appending(path: "audit.json")
        let ingress = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: AdmissionSecrets(),
            now: { admissionDate }, idempotentDurableSink: true) { event in
                await gate.enter(); return await hub.ingest(event)
            }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        #expect(await ingress.process(request()).status == 401)
        let reopened = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: AdmissionSecrets(),
            now: { admissionDate }, idempotentDurableSink: true) { await hub.ingest($0) }
        let retry = await reopened.process(request())
        await gate.release()
        let initial = await first.value
        #expect(retry.status == 503 && initial.status == 202)
        await hub.cancel()
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let runs = await restored.retryPendingEvents(executor: executor, now: admissionDate)
        expectNoDifference(runs.map(\.automationID), [routine.id])
        #expect(await executor.executions() == 1)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).isEmpty)
    }

    @Test(arguments: ["unchanged", "replace", "remove-add", "stop"])
    func verifiedRouteIsRecheckedAtTheDurableEventHandoff(mutation: String) async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let executor = DurableAdmissionExecutor()
        let routine = try await service.save(.init(agentID: UUID(), name: "Webhook", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let gate = AdmissionGate(), box = AdmissionAuthorityBox()
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                await gate.enter()
                guard let authority = box.get() else { return false }
                let scope = AutomationEventScope(accountID: "local", commit: { operation in
                    try authority.commit(admission, event: event, operation: operation)
                })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        try await ingress.saveRoute(route)
        let pending = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        if mutation == "replace" { try await replace(route, on: ingress) }
        if mutation == "remove-add" { try await ingress.removeRoute(id: route.id); try await ingress.saveRoute(route) }
        if mutation == "stop" { try await ingress.stop() }
        await gate.release()
        let response = await pending.value
        await hub.cancel()
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let runs = await restored.retryPendingEvents(executor: executor, now: admissionDate)
        if mutation == "unchanged" {
            #expect(response.status == 202)
            expectNoDifference(runs.map(\.automationID), [routine.id])
        } else {
            #expect(response.status == 503)
            #expect(runs.isEmpty)
        }
    }

    @Test(arguments: ["unchanged", "replace", "remove-add", "disable", "unrelated", "temporarily-unreadable"])
    func queuedWebhookRevalidatesItsOriginalRouteAfterReopen(mutation: String) async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), executor = RouteAwareAdmissionExecutor(box: box)
        let routine = try await service.save(.init(agentID: UUID(), name: "Webhook", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = box.get(), let routeLease = try? authority.retainRoute(admission, event: event) else { return false }
                let scope = AutomationEventScope(accountID: "local", ingressLease: routeLease, ingressAuthority: authority,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        try await ingress.saveRoute(route)
        #expect(await ingress.process(request()).status == 202)
        await hub.cancel()
        if mutation == "replace" { try await replace(route, on: ingress) }
        if mutation == "remove-add" { try await ingress.removeRoute(id: route.id); try await ingress.saveRoute(route) }
        if mutation == "disable" { var disabled = route; disabled.enabled = false; try await replace(disabled, on: ingress) }
        if mutation == "unrelated" {
            _ = try await ingress.saveRoute(.init(id: otherConnector, name: "Unrelated", provider: .generic, secretReference: "other"))
        }
        let reopened = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate }) { _ in true }
        box.set(reopened.admissionAuthority)
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        if mutation == "temporarily-unreadable" {
            try blockState(root)
            #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).isEmpty)
            try unblockState(root)
        }
        let runs = await restored.retryPendingEvents(executor: executor, now: admissionDate)
        if ["unchanged", "unrelated", "temporarily-unreadable"].contains(mutation) {
            expectNoDifference(runs.map(\.automationID), [routine.id])
            #expect(await executor.eventIDs() == ["event-1"])
        } else {
            #expect(runs.isEmpty)
            #expect(await executor.eventIDs().isEmpty)
            #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).isEmpty)
        }
    }

    @Test func queuedRouteRevocationBetweenCheckAndExecutionAdmissionFailsClosed() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), gate = RouteCommitGate(), executor = RouteAwareAdmissionExecutor(box: box, gate: gate)
        _ = try await service.save(.init(agentID: UUID(), name: "Webhook", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = box.get(), let lease = try? authority.retainRoute(admission, event: event) else { return false }
                let scope = AutomationEventScope(accountID: "local", ingressLease: lease, ingressAuthority: authority,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        try await ingress.saveRoute(route)
        #expect(await ingress.process(request()).status == 202)
        await hub.cancel()
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let pending = Task { await restored.retryPendingEvents(executor: executor, now: admissionDate) }
        defer { gate.release.signal(); pending.cancel() }
        var entered = false
        for _ in 0..<300 {
            if gate.hasEntered() { entered = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(entered)
        try await ingress.removeRoute(id: route.id)
        try await ingress.saveRoute(route)
        gate.release.signal()
        #expect(await pending.value.isEmpty)
        #expect(await executor.eventIDs().isEmpty)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).isEmpty)
    }

    @Test func revokedQueuedSourceDoesNotSuppressAnotherRouteInSameBatch() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), executor = RouteAwareAdmissionExecutor(box: box)
        let trigger = AutomationTrigger.anyOf([
            .event(.init(connectorID: connector, kind: "deploy")),
            .event(.init(connectorID: otherConnector, kind: "deploy"))
        ])
        _ = try await service.save(.init(agentID: UUID(), name: "Webhook", prompt: "No inference",
            trigger: trigger, createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = box.get(), let lease = try? authority.retainRoute(admission, event: event) else { return false }
                let scope = AutomationEventScope(accountID: "local", ingressLease: lease, ingressAuthority: authority,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        let second = AutomationIngressRoute(id: otherConnector, name: "Other", provider: .generic, secretReference: "other")
        try await ingress.saveRoute(route); try await ingress.saveRoute(second)
        func signed(_ route: AutomationIngressRoute, id: String) -> AutomationHTTPRequest {
            let body = Data("{\"kind\":\"deploy\",\"externalEventID\":\"\(id)\",\"payload\":{}}".utf8)
            let timestamp = Int64(admissionDate.timeIntervalSince1970)
            return .init(method: "POST", path: route.path, headers: [
                "content-type": "application/json", "x-filicon-timestamp": String(timestamp), "x-filicon-nonce": id,
                "x-filicon-signature": AutomationIngressSignatureVerifier.genericSignature(
                    secret: admissionSecret, timestamp: timestamp, nonce: id, body: body)
            ], body: body)
        }
        #expect(await ingress.process(signed(route, id: "first")).status == 202)
        #expect(await ingress.process(signed(second, id: "second")).status == 202)
        await hub.cancel()
        try await ingress.removeRoute(id: route.id)
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == ["second"])
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).isEmpty)
    }

    @Test func unavailableSourcePreservesPerAutomationFIFOWithoutBlockingOtherAutomations() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), executor = RouteAwareAdmissionExecutor(box: box)
        _ = try await service.save(.init(agentID: UUID(), name: "First", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        _ = try await service.save(.init(agentID: UUID(), name: "Independent", prompt: "No inference",
            trigger: .event(.init(connectorID: otherConnector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = box.get(), let lease = try? authority.retainRoute(admission, event: event) else { return false }
                let scope = AutomationEventScope(accountID: "local", ingressLease: lease, ingressAuthority: authority,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        try await ingress.saveRoute(route)
        #expect(await ingress.process(request()).status == 202)
        await hub.cancel()
        #expect(await service.enqueueEvents([event("second"), event("other", connector: otherConnector)], executor: executor))
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        try blockState(root)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == ["other"])
        try unblockState(root)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == ["other", "event-1", "second"])
    }

    @Test func targetedFireCannotOvertakeEarlierPendingEventForSameAutomation() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), executor = RouteAwareAdmissionExecutor(box: box)
        let ingress = try controller(root) { _ in true }
        box.set(ingress.admissionAuthority)
        _ = try await service.save(.init(agentID: UUID(), name: "First", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        #expect(await service.enqueueEvents([event("first")], executor: executor))
        #expect(await service.fire(events: [event("second")], executor: executor, now: admissionDate).isEmpty)
        #expect(await executor.eventIDs().isEmpty)
        #expect(await service.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == ["first", "second"])
    }

    @Test func failedFirstBatchCannotLetLaterBatchOvertakeIt() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let box = AdmissionAuthorityBox(), gate = RouteCommitGate(armed: false), executor = RouteAwareAdmissionExecutor(box: box, gate: gate)
        _ = try await service.save(.init(agentID: UUID(), name: "First", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .seconds(60))
        let ingress = try AutomationIngressController(stateURL: root.appending(path: "state.json"),
            auditURL: root.appending(path: "audit.json"), secrets: AdmissionSecrets(), now: { admissionDate },
            idempotentDurableSink: true, verifiedSink: { event, admission in
                guard let authority = box.get(), let lease = try? authority.retainRoute(admission, event: event) else { return false }
                let scope = AutomationEventScope(accountID: "local", ingressLease: lease, ingressAuthority: authority,
                    commit: { operation in try authority.commit(admission, event: event, operation: operation) })
                return await hub.ingest(event, scope: scope)
            })
        box.set(ingress.admissionAuthority)
        try await ingress.saveRoute(route)
        #expect(await ingress.process(request()).status == 202)
        await hub.cancel()
        let following = (1...25).map { event("after-\($0)") }
        #expect(await service.enqueueEvents(following, executor: executor))
        gate.arm()
        let restored = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let pending = Task { await restored.retryPendingEvents(executor: executor, now: admissionDate) }
        defer { gate.release.signal(); pending.cancel() }
        var entered = false
        for _ in 0..<300 {
            if gate.hasEntered() { entered = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(entered)
        try await ingress.removeRoute(id: route.id)
        gate.release.signal()
        #expect(await pending.value.isEmpty)
        #expect(await executor.eventIDs().isEmpty)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == following.map(\.externalEventID))
    }

    @Test func versionFivePendingEventsMigrateWithoutInventingIngressAuthority() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "automations.json"), service = try AutomationService(storeURL: store)
        let box = AdmissionAuthorityBox(), executor = RouteAwareAdmissionExecutor(box: box)
        let ingress = try controller(root) { _ in true }
        box.set(ingress.admissionAuthority)
        _ = try await service.save(.init(agentID: UUID(), name: "First", prompt: "No inference",
            trigger: .event(.init(connectorID: connector, kind: "deploy")), createdAt: admissionDate), now: admissionDate)
        #expect(await service.enqueueEvents([event("old")], executor: executor))
        var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store)) as? [String: Any])
        document["schemaVersion"] = 5
        var pending = try #require(document["pendingEvents"] as? [[String: Any]])
        for index in pending.indices { pending[index].removeValue(forKey: "source") }
        document["pendingEvents"] = pending
        try JSONSerialization.data(withJSONObject: document).write(to: store, options: .atomic)
        let restored = try AutomationService(storeURL: store)
        let migrated = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store)) as? [String: Any])
        #expect(migrated["schemaVersion"] as? Int == 7)
        #expect(await restored.retryPendingEvents(executor: executor, now: admissionDate).count == 1)
        #expect(await executor.eventIDs() == ["old"])
    }
    /// Make only this isolated fixture's state unwritable; preserve its original bytes.
    private func blockState(_ root: URL) throws {
        let url = root.appending(path: "state.json")
        try FileManager.default.moveItem(at: url, to: root.appending(path: "state.backup"))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }
    private func unblockState(_ root: URL) throws {
        try FileManager.default.removeItem(at: root.appending(path: "state.json")) // Empty fixture directory only.
        try FileManager.default.moveItem(at: root.appending(path: "state.backup"), to: root.appending(path: "state.json"))
    }

    @Test func confirmedQueueRejectionReleasesNonceButAcceptedDeliveryStaysConsumedAfterReopen() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink(rejections: 1)
        let ingress = try controller(root) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        let rejectedStatus = await ingress.process(request()).status
        expectNoDifference(rejectedStatus, 503)
        let retryStatus = await ingress.process(request()).status
        expectNoDifference(retryStatus, 202)
        let replayStatus = await ingress.process(request()).status
        expectNoDifference(replayStatus, 401)
        let reopened = try controller(root) { await sink.accept($0) }
        let reopenedStatus = await reopened.process(request()).status
        expectNoDifference(reopenedStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 2)
        let dispositions = await ingress.audits().map(\.disposition)
        expectNoDifference(dispositions, [.rejected, .accepted, .rejected])
    }

    @Test func failedReservationNeverCallsSinkAndCanRetryAfterStorageRepair() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink()
        let ingress = try controller(root) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        try blockState(root)
        let failedStatus = await ingress.process(request()).status
        expectNoDifference(failedStatus, 500)
        let callsBeforeRepair = await sink.calls
        expectNoDifference(callsBeforeRepair, 0)
        try unblockState(root)
        let retryStatus = await ingress.process(request()).status
        expectNoDifference(retryStatus, 202)
        let callsAfterRepair = await sink.calls
        expectNoDifference(callsAfterRepair, 1)
    }

    @Test func failedReleasePersistsReplayProtectionAndFailsClosed() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink(rejections: 1)
        let ingress = try controller(root) { event in
            await gate.enter()
            return await sink.accept(event)
        }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        do { try blockState(root) } catch { await gate.release(); _ = await first.value; throw error }
        await gate.release()
        let failedStatus = await first.value.status
        expectNoDifference(failedStatus, 500)
        let replayStatus = await ingress.process(request()).status
        // An unreadable state file fails closed with a persistence error; once
        // restored, the already-reserved nonce still rejects the replay.
        expectNoDifference(replayStatus, 500)
        try unblockState(root)
        let reopened = try controller(root) { await sink.accept($0) }
        let reopenedStatus = await reopened.process(request()).status
        expectNoDifference(reopenedStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 1)
    }

    @Test func auditFailureAfterHandoffAcknowledgesDeliveryAndRetainsNonce() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink()
        let ingress = try controller(root) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        try FileManager.default.createDirectory(at: root.appending(path: "audit.json"), withIntermediateDirectories: false)
        let acceptedStatus = await ingress.process(request()).status
        expectNoDifference(acceptedStatus, 202)
        let replayStatus = await ingress.process(request()).status
        expectNoDifference(replayStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 1)
        let auditCount = await ingress.audits().count
        expectNoDifference(auditCount, 0)
    }

    @Test(arguments: ["disable", "remove", "rotate", "provider", "disable-enable", "remove-add", "stop", "rebind"])
    func routeAndListenerChangesInvalidateRequestsWaitingForSecrets(_ mutation: String) async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink()
        let ingress = try controller(root, secrets: GatedAdmissionSecrets(gate: gate)) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        do {
            var changed = route
            switch mutation {
            case "disable", "disable-enable":
                changed.enabled = false; try await replace(changed, on: ingress)
                if mutation == "disable-enable" { try await replace(route, on: ingress) }
            case "remove", "remove-add":
                try await ingress.removeRoute(id: route.id)
                if mutation == "remove-add" { try await ingress.saveRoute(route) }
            case "rotate": changed.secretReference = "replacement"; try await replace(changed, on: ingress)
            case "provider": changed.provider = .slack; try await replace(changed, on: ingress)
            case "rebind": try await ingress.start()
            default: try await ingress.stop()
            }
        } catch { await gate.release(); _ = await first.value; throw error }
        await gate.release()
        let staleStatus = await first.value.status
        expectNoDifference(staleStatus, 404)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 0)
        if mutation == "rebind" { try await ingress.stop() }
        if mutation == "disable-enable" || mutation == "remove-add" {
            let freshStatus = await ingress.process(request()).status
            expectNoDifference(freshStatus, 202)
        }
    }

    @Test func bufferedOldListenerRequestsAreRejectedBeforeSecretLookup() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let sink = AdmissionSink()
        let ingress = try controller(root) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        try await ingress.stop()
        let staleStatus = await ingress.process(request(), expectedGeneration: 0).status
        expectNoDifference(staleStatus, 404)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 0)
        let state = await ingress.status().state
        expectNoDifference(state, .stopped)
    }

    @Test func unrelatedRouteEditDoesNotInvalidateRequest() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink()
        let ingress = try controller(root, secrets: GatedAdmissionSecrets(gate: gate)) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        do {
            try await ingress.saveRoute(.init(id: otherConnector, name: "Unrelated", provider: .generic, secretReference: "other"))
        } catch { await gate.release(); _ = await first.value; throw error }
        await gate.release()
        let status = await first.value.status
        expectNoDifference(status, 202)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 1)
    }

    @Test func stoppingAfterHandoffDoesNotPretendToRetractAcceptedWork() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink()
        let ingress = try controller(root) { event in
            await gate.enter()
            return await sink.accept(event)
        }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        do { try await ingress.stop() } catch { await gate.release(); _ = await first.value; throw error }
        await gate.release()
        let acceptedStatus = await first.value.status
        expectNoDifference(acceptedStatus, 202)
        let reopened = try controller(root) { await sink.accept($0) }
        let replayStatus = await reopened.process(request()).status
        expectNoDifference(replayStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 1)
    }

    @Test(arguments: [false, true])
    func failedRouteEditsDoNotChangeRuntimeAuthority(_ remove: Bool) async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let ingress = try controller(root) { _ in true }
        try await ingress.saveRoute(route)
        try blockState(root)
        do {
            if remove { try await ingress.removeRoute(id: route.id) }
            else { var changed = route; changed.enabled = false; try await replace(changed, on: ingress) }
            Issue.record("Expected persistence failure")
        } catch { #expect(error is AutomationIngressError) }
        let routes = await ingress.routes()
        expectNoDifference(routes, [route])
        try unblockState(root)
        let retryStatus = await ingress.process(request()).status
        expectNoDifference(retryStatus, 202)
    }

    @Test func freshnessIsCheckedAfterSecretLookupNotBeforeIt() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink(), clock = AdmissionClock()
        let ingress = try controller(root, secrets: GatedAdmissionSecrets(gate: gate), clock: clock) { await sink.accept($0) }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        clock.advance(301)
        await gate.release()
        let staleStatus = await first.value.status
        expectNoDifference(staleStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 0)
        let freshStatus = await ingress.process(request(date: clock.now())).status
        expectNoDifference(freshStatus, 202)
    }

    @Test func pendingNonceDoesNotExpireDuringHandoffAndCompletionRefreshesReplayWindow() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = AdmissionGate(), sink = AdmissionSink(), clock = AdmissionClock()
        let ingress = try controller(root, clock: clock) { event in
            await gate.enter()
            return await sink.accept(event)
        }
        try await ingress.saveRoute(route)
        let first = Task { await ingress.process(request()) }
        await gate.waitUntilEntered()
        clock.advance(301)
        let concurrent = await ingress.process(request(date: clock.now()))
        await gate.release()
        expectNoDifference(concurrent.status, 401)
        let acceptedStatus = await first.value.status
        expectNoDifference(acceptedStatus, 202)
        let replayStatus = await ingress.process(request(date: clock.now())).status
        expectNoDifference(replayStatus, 401)
        let reopened = try controller(root, clock: clock) { await sink.accept($0) }
        let reopenedStatus = await reopened.process(request(date: clock.now())).status
        expectNoDifference(reopenedStatus, 401)
        let sinkCalls = await sink.calls
        expectNoDifference(sinkCalls, 1)
    }

    @Test func batcherIdentityIncludesConnectorWithoutChangingDuplicateReturnContract() async {
        let batcher = AutomationEventBatcher(debounce: .seconds(3_600)) { _, _ in }
        let firstQueued = await batcher.enqueue(event("same"), automationID: connector)
        expectNoDifference(firstQueued, true)
        let duplicateQueued = await batcher.enqueue(event("same"), automationID: connector)
        expectNoDifference(duplicateQueued, false)
        let otherQueued = await batcher.enqueue(event("same", connector: otherConnector), automationID: connector)
        expectNoDifference(otherQueued, true)
        let queuedCount = await batcher.queuedCount(automationID: connector)
        expectNoDifference(queuedCount, 2)
        await batcher.cancel(automationID: connector)
    }

    @Test func hubAcknowledgesQueuedDuplicateEvenAtCapacityAndFullQueueCanBeRetried() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let service = try AutomationService(storeURL: root.appending(path: "routines.json"))
        let hub = AutomationTriggerHub(service: service, executor: UnusedAdmissionExecutor(), debounce: .seconds(3_600))
        let ingress = try controller(root) { await hub.ingest($0) }
        try await ingress.saveRoute(route)
        let acceptedStatus = await ingress.process(request()).status
        expectNoDifference(acceptedStatus, 202)
        let resignedStatus = await ingress.process(request(nonce: "resigned-retry")).status
        expectNoDifference(resignedStatus, 202)
        let otherQueued = await hub.ingest(event("event-1", connector: otherConnector))
        expectNoDifference(otherQueued, true)
        for index in 2..<AutomationService.maximumQueuedEvents {
            #expect(await hub.ingest(event("fill-\(index)")))
        }
        let queuedCount = await hub.queuedCount()
        expectNoDifference(queuedCount, AutomationService.maximumQueuedEvents)
        let duplicateStatus = await ingress.process(request(nonce: "duplicate-at-capacity")).status
        expectNoDifference(duplicateStatus, 202)
        let overflowQueued = await hub.ingest(event("overflow"))
        expectNoDifference(overflowQueued, false)
        // The other route has no queued copy of this event; its failed delivery must remain retryable.
        let second = AutomationIngressRoute(id: UUID(uuidString: "00000000-0000-0000-0000-000000000053")!,
                                            name: "Full queue fixture", provider: .generic, secretReference: "fixture")
        try await ingress.saveRoute(second)
        let signed = request(nonce: "full-retry")
        let full = AutomationHTTPRequest(method: signed.method, path: second.path, headers: signed.headers, body: signed.body)
        let fullStatus = await ingress.process(full).status
        expectNoDifference(fullStatus, 503)
        await hub.cancel()
        let retryStatus = await ingress.process(full).status
        expectNoDifference(retryStatus, 202)
        let remainingCount = await hub.queuedCount()
        expectNoDifference(remainingCount, 1)
        await hub.cancel()
    }
}
