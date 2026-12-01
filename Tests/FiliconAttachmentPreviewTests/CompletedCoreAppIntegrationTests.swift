import Foundation
import Security
import CryptoKit
import Combine
import Testing
@testable import Filicon
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconRichContent

private actor AppCloudTransportProbe: CloudAgentTransport {
    private(set) var requests: [CloudAgentHTTPRequest] = []
    private var polls = 0

    func send(
        _ request: CloudAgentHTTPRequest, timeout: TimeInterval, maximumResponseBytes: Int
    ) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        let path = request.url.path
        let run: CloudAgentRemoteRun
        if request.method == .post && path.hasSuffix("/cancel") {
            run = .init(id: "remote-1", agentID: "agent-1", status: .cancelled, revision: 2)
        } else if request.method == .get && path.hasSuffix("/runs/remote-1") {
            polls += 1
            run = .init(id: "remote-1", agentID: "agent-1", status: .running, revision: 1)
        } else {
            run = .init(id: "remote-1", agentID: "agent-1", status: .running, revision: 1)
        }
        return .init(statusCode: 200, body: try JSONEncoder().encode(run))
    }

    func captured() -> [CloudAgentHTTPRequest] { requests }
}

private struct FastCloudSleeper: CloudAgentSleeper {
    func sleep(seconds: TimeInterval) async throws { try await Task.sleep(for: .milliseconds(10)) }
}

private actor AppCloudObservationGate {
    private(set) var entered = false
    private(set) var finished = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
    func markFinished() { finished = true }
}

private actor AppCloudWarningProbe {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor AppCloudRecoveryIDProbe {
    private(set) var ids: [String?] = []
    func record(_ id: String?) { ids.append(id) }
}

@MainActor private final class CloudPendingRefreshProbe { var count = 0 }

private actor AppCloudStartStorageFailureTransport: CloudAgentTransport {
    let database: URL
    let cancelFails: Bool
    let agentID: String
    let terminal: Bool
    private(set) var requests: [CloudAgentHTTPRequest] = []
    init(root: URL, cancelFails: Bool, agentID: String = "agent-1", terminal: Bool = false) {
        database = root.appending(path: ".cloud-run-recovery/runs.sqlite")
        self.cancelFails = cancelFails
        self.agentID = agentID
        self.terminal = terminal
    }
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        if request.url.path.hasSuffix("/cancel") {
            if cancelFails { throw CloudAgentError.disconnected }
            let cancelled = CloudAgentRemoteRun(id: "start-write-run", agentID: agentID, status: .cancelled, revision: 2)
            return .init(statusCode: 200, body: try JSONEncoder().encode(cancelled))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('DROP TABLE cloud_runs'); c.commit()", database.path]
        try process.run()
        let deadline = ContinuousClock.now + .seconds(10)
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard !process.isRunning, process.terminationStatus == 0 else {
            if process.isRunning { process.terminate() }
            throw CloudAgentError.disconnected
        }
        let started = CloudAgentRemoteRun(id: "start-write-run", agentID: agentID, status: terminal ? .succeeded : .running, revision: 1)
        return .init(statusCode: 202, body: try JSONEncoder().encode(started))
    }
}

private actor AppCloudBlockedPollTransport: CloudAgentTransport {
    private var poll: CheckedContinuation<CloudAgentHTTPResponse, Never>?
    private let runID: String
    private let agentID: String
    private let cancelFails: Bool
    private let cancelGate: AppCloudObservationGate?
    var pollIsWaiting: Bool { poll != nil }
    private(set) var requests: [CloudAgentHTTPRequest] = []
    init(runID: String = "remote-1", agentID: String = "agent-1", cancelFails: Bool = false, cancelGate: AppCloudObservationGate? = nil) {
        self.runID = runID; self.agentID = agentID; self.cancelFails = cancelFails; self.cancelGate = cancelGate
    }
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        if request.url.path.hasSuffix("/cancel") {
            await cancelGate?.pause()
            if cancelFails { throw CloudAgentError.disconnected }
            let run = CloudAgentRemoteRun(id: runID, agentID: agentID, status: .cancelled, revision: 2)
            return .init(statusCode: 200, body: try JSONEncoder().encode(run))
        }
        return await withCheckedContinuation { poll = $0 }
    }
    func releasePoll() throws {
        let run = CloudAgentRemoteRun(id: runID, agentID: agentID, status: .running, revision: 1)
        let response = CloudAgentHTTPResponse(statusCode: 200, body: try JSONEncoder().encode(run))
        poll?.resume(returning: response)
        poll = nil
    }
}

private actor AppCloudBlockedStartTransport: CloudAgentTransport {
    private var start: CheckedContinuation<CloudAgentHTTPResponse, Never>?
    private let mode: String
    private let cancelGate: AppCloudObservationGate?
    private(set) var requests: [CloudAgentHTTPRequest] = []
    private(set) var cancellationTaskWasCancelled: Bool?
    var startIsWaiting: Bool { start != nil }

    init(mode: String, cancelGate: AppCloudObservationGate? = nil) { self.mode = mode; self.cancelGate = cancelGate }

    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        if request.url.path.hasSuffix("/cancel") {
            cancellationTaskWasCancelled = Task.isCancelled
            await cancelGate?.pause()
            if mode == "failure" { throw CloudAgentError.disconnected }
            let status: CloudAgentRemoteStatus = ["cancelled", "stale", "wrong-agent"].contains(mode) ? .cancelled : .running
            let revision: UInt64 = mode == "stale" ? 0 : 2
            let run = CloudAgentRemoteRun(id: "late-start-run", agentID: mode == "wrong-agent" ? "other-agent" : "agent-1", status: status, revision: revision)
            return .init(statusCode: 200, body: try JSONEncoder().encode(run))
        }
        return await withCheckedContinuation { start = $0 }
    }

    func releaseStart() throws {
        let response: CloudAgentHTTPResponse
        if mode == "start-failure" {
            response = .init(statusCode: 503, body: Data())
        } else {
            let run = CloudAgentRemoteRun(id: "late-start-run", agentID: "agent-1", status: .running, revision: 1)
            response = .init(statusCode: 202, body: try JSONEncoder().encode(run))
        }
        start?.resume(returning: response)
        start = nil
    }
}

private actor AppCloudLaunchTransport: CloudAgentTransport {
    let agentID: String
    private(set) var requests: [CloudAgentHTTPRequest] = []
    init(agentID: UUID) { self.agentID = agentID.uuidString.lowercased() }
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        let runID: String
        if request.method == .post, request.url.path.hasSuffix("/runs") { runID = "new-run" }
        else if request.method == .get { runID = request.url.lastPathComponent }
        else { throw CloudAgentError.invalidSchema }
        let run = CloudAgentRemoteRun(id: runID, agentID: agentID, status: .succeeded, revision: 1, output: "done")
        return .init(statusCode: 200, body: try JSONEncoder().encode(run))
    }
}

private struct AppCloudFailedTransport: CloudAgentTransport {
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        let run = CloudAgentRemoteRun(id: "failed-run", agentID: "agent-1", status: .failed, revision: 1, error: "fixture failure")
        return .init(statusCode: 200, body: try JSONEncoder().encode(run))
    }
}

private struct AppCloudDisconnectedStartTransport: CloudAgentTransport {
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        throw CloudAgentError.disconnected
    }
}

private actor AppCloudRejectedStartTransport: CloudAgentTransport {
    private(set) var requests: [CloudAgentHTTPRequest] = []
    func send(_ request: CloudAgentHTTPRequest, timeout: TimeInterval,
              maximumResponseBytes: Int) async throws -> CloudAgentHTTPResponse {
        requests.append(request)
        return .init(statusCode: 400, body: Data())
    }
}

@Suite("Completed core app wiring")
struct CompletedCoreAppIntegrationTests {
    @Test func cloudCredentialBindingsRejectChangedAndRestoredSecrets() async throws {
        let service = "com.filicon.test.cloud-binding.\(UUID())"
        let credentials = KeychainCredentialStore(service: service)
        let ref = CredentialRef(providerID: "cloud-agent", account: "fixture")
        defer {
            for itemService in [service, service + ".cloud-binding"] {
                SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                               kSecAttrService as String: itemService] as CFDictionary)
            }
        }
        try await credentials.setCloudCredential("FAKE-CLOUD-A", for: ref)
        let original = try await credentials.cloudCredentialBinding(for: ref)
        let provider = AppCloudBearerProvider(credentials: credentials, expectedBinding: original)
        let reference = try #require(CloudAgentBearerReference(rawValue: "fixture"))
        #expect(original.count == 64 && !original.contains("FAKE-CLOUD"))
        #expect(try await credentials.cloudCredentialValue(for: ref, expectedBinding: original) == "FAKE-CLOUD-A")
        #expect(try await provider.bearer(for: reference) == "FAKE-CLOUD-A")
        try await credentials.setCloudCredential("FAKE-CLOUD-B", for: ref)
        let changed = try await credentials.cloudCredentialBinding(for: ref)
        #expect(changed != original)
        await #expect(throws: CredentialStoreError.cloudCredentialChanged) {
            try await credentials.cloudCredentialValue(for: ref, expectedBinding: original)
        }
        await #expect(throws: CredentialStoreError.cloudCredentialChanged) {
            try await provider.bearer(for: reference)
        }
        try await credentials.setCloudCredential("FAKE-CLOUD-A", for: ref)
        let restored = try await credentials.cloudCredentialBinding(for: ref)
        #expect(restored != original && restored != changed)
        try await credentials.set("FAKE-EXTERNAL-CHANGE", for: ref)
        await #expect(throws: CredentialStoreError.cloudCredentialChanged) {
            try await credentials.cloudCredentialValue(for: ref, expectedBinding: restored)
        }
    }

    @Test @MainActor func manualCloudTaskStartsANewRunInsteadOfReattachingAnOldOne() async throws {
        let root = TestScratch.directory.appending(path: "cloud-manual-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Cloud fixture")
        let key = "FiliconCloudAgentRun.\(agent.id.uuidString.lowercased())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = ""
        await model.bootstrap()
        model.cloudAgentEndpoint = "https://cloud.example.test/v1"
        model.cloudAgentCredentialReference = ""
        UserDefaults.standard.set("old-run", forKey: key)
        await model.launchAgentTask(kind: .cloud, agentID: agent.id, title: "New task", prompt: "NEW_PROMPT")
        let deadline = ContinuousClock.now + .seconds(20)
        while (await transport.requests.isEmpty), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(request.method == .post && request.url.path.hasSuffix("/runs"))
        let body = try #require(request.body)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["prompt"] as? String == "NEW_PROMPT")
        for _ in 0..<500 {
            await model.reloadAgentTasks()
            if model.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .succeeded }))
        #expect(UserDefaults.standard.string(forKey: key) == "old-run")
    }

    @Test func cloudRecoverySlotsSeparateTasksAccountsAndServices() throws {
        let suite = "filicon-cloud-recovery-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = "/fixture/\(UUID())", agent = UUID()
        let scope = AppCloudRecoveryScope(root: root, accountID: "account-a",
            endpoint: "https://one.example/v1", credentialReference: "credential-a")
        let first = scope.key(agentID: agent, taskID: UUID()), second = scope.key(agentID: agent, taskID: UUID())
        defaults.set("remote-one", forKey: first)
        defaults.set("remote-two", forKey: second)
        defaults.set("malformed", forKey: first + ".extra")
        let entries = scope.entries(defaults: defaults)
        #expect(Set(entries.map(\.remoteRunID)) == ["remote-one", "remote-two"])
        #expect(Set(entries.map(\.key)) == [first, second])
        #expect(entries.allSatisfy { $0.agentID == agent })
        for other in [
            AppCloudRecoveryScope(root: root + "-other", accountID: "account-a", endpoint: "https://one.example/v1", credentialReference: "credential-a"),
            AppCloudRecoveryScope(root: root, accountID: "account-b", endpoint: "https://one.example/v1", credentialReference: "credential-a"),
            AppCloudRecoveryScope(root: root, accountID: "account-a", endpoint: "https://two.example/v1", credentialReference: "credential-a"),
            AppCloudRecoveryScope(root: root, accountID: "account-a", endpoint: "https://one.example/v1", credentialReference: "credential-b"),
        ] { #expect(other.entries(defaults: defaults).isEmpty) }
    }

    @Test @MainActor func credentialRotationRequiresFreshReviewOfOlderScopedRuns() async throws {
        let root = TestScratch.directory.appending(path: "cloud-credential-review-\(UUID())")
        let service = "com.filicon.test.cloud-recovery.\(UUID())"
        let credentials = KeychainCredentialStore(service: service)
        let ref = CredentialRef(providerID: "cloud-agent", account: "fixture")
        defer {
            try? FileManager.default.removeItem(at: root)
            for itemService in [service, service + ".cloud-binding"] {
                SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                               kSecAttrService as String: itemService] as CFDictionary)
            }
        }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Credential fixture")
        try await credentials.setCloudCredential("FAKE-A", for: ref)
        let bindingA = try await credentials.cloudCredentialBinding(for: ref)
        try await credentials.setCloudCredential("FAKE-B", for: ref)
        let bindingB = try await credentials.cloudCredentialBinding(for: ref)
        let endpoint = "https://cloud.example.test/v1"
        let scopeA = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local",
            endpoint: endpoint, credentialReference: "fixture", credentialBinding: bindingA)
        let scopeB = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local",
            endpoint: endpoint, credentialReference: "fixture", credentialBinding: bindingB)
        let oldKey = scopeA.key(agentID: agent.id, taskID: UUID())
        let currentKey = scopeB.key(agentID: agent.id, taskID: UUID())
        let pendingKey = scopeB.key(agentID: agent.id, taskID: UUID())
        let parts = currentKey.split(separator: ".")
        let v2Key = "FiliconCloudAgentRun.v2.\(parts[2]).\(agent.id.uuidString.lowercased()).\(UUID().uuidString.lowercased())"
        defer {
            for key in [oldKey, currentKey, pendingKey, v2Key] { UserDefaults.standard.removeObject(forKey: key) }
            for scope in [scopeA, scopeB] {
                for entry in scope.entries(defaults: .standard) { UserDefaults.standard.removeObject(forKey: entry.key) }
            }
        }
        UserDefaults.standard.set("old-run", forKey: oldKey)
        UserDefaults.standard.set("current-run", forKey: currentKey)
        UserDefaults.standard.set("v2-run", forKey: v2Key)
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            cloudAgentTransportOverride: transport, credentialStoreOverride: credentials)
        model.cloudAgentEndpoint = endpoint
        model.cloudAgentCredentialReference = "fixture"
        await model.bootstrap()
        let durable = try CloudRunRecoveryStore(rootURL: root)
        let deadline = ContinuousClock.now + .seconds(20)
        while await transport.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await transport.requests.map(\.url.lastPathComponent) == ["current-run"])
        #expect(Set(model.legacyCloudRunCandidates.map(\.sourceKey)) == [oldKey, v2Key])
        let oldCandidate = try #require(model.legacyCloudRunCandidates.first(where: { $0.sourceKey == oldKey }))
        let staleReview = try #require(model.legacyCloudRunReview(for: oldCandidate))
        UserDefaults.standard.set("pending-run", forKey: pendingKey)
        try await credentials.setCloudCredential("FAKE-C", for: ref)
        await model.reloadAgentTasks()
        #expect(model.legacyCloudRunCandidates.contains(where: { $0.sourceKey == pendingKey }))
        await model.resumeReviewedLegacyCloudRun(staleReview)
        #expect(await transport.requests.count == 1)
        #expect(try durable.value(for: oldKey) == "old-run")
        #expect(try durable.value(for: v2Key) == "v2-run")
        #expect(UserDefaults.standard.string(forKey: oldKey) == nil)
        let legacy = try #require(model.legacyCloudRunCandidates.first(where: { $0.sourceKey == v2Key }))
        let freshReview = try #require(model.legacyCloudRunReview(for: legacy))
        await model.resumeReviewedLegacyCloudRun(freshReview)
        let reviewDeadline = ContinuousClock.now + .seconds(20)
        while await transport.requests.count < 2, ContinuousClock.now < reviewDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await transport.requests.map(\.url.lastPathComponent) == ["current-run", "v2-run"])
        #expect(try durable.value(for: v2Key) == nil)
        #expect(try durable.value(for: oldKey) == "old-run")
    }

    @Test @MainActor func startupResumesEveryRunOnlyInTheCurrentRecoveryScope() async throws {
        let root = TestScratch.directory.appending(path: "cloud-scoped-startup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Scoped fixture")
        let endpoint = "https://cloud.example.test/v1"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local",
            endpoint: endpoint, credentialReference: "")
        let otherScope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "other-account",
            endpoint: endpoint, credentialReference: "")
        let first = scope.key(agentID: agent.id, taskID: UUID()), second = scope.key(agentID: agent.id, taskID: UUID())
        let foreign = otherScope.key(agentID: agent.id, taskID: UUID())
        defer { for key in [first, second, foreign] { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set("run-one", forKey: first)
        UserDefaults.standard.set("run-two", forKey: second)
        UserDefaults.standard.set("foreign-run", forKey: foreign)
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = endpoint
        model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if await transport.requests.filter({ $0.method == .get }).count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await transport.requests
        #expect(Set(requests.map(\.url.lastPathComponent)) == ["run-one", "run-two"])
        #expect(requests.allSatisfy { $0.method == .get })
        for _ in 0..<500 {
            await model.reloadAgentTasks()
            if model.agentAsyncTasks.filter({ $0.agentID == agent.id && $0.status == .succeeded }).count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.agentAsyncTasks.filter({ $0.agentID == agent.id && $0.status == .succeeded }).count == 2)
        #expect(UserDefaults.standard.string(forKey: first) == nil)
        #expect(UserDefaults.standard.string(forKey: second) == nil)
        #expect(UserDefaults.standard.string(forKey: foreign) == "foreign-run")
        let durable = try CloudRunRecoveryStore(rootURL: root)
        #expect(try durable.value(for: first) == nil)
        #expect(try durable.value(for: second) == nil)
    }

    @Test(arguments: ["release", "account-aba", "scope-aba", "migration-conflict"]) @MainActor func startupDefersRecoveryUntilAnotherProcessReleasesSlot(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "cloud-process-startup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Process fixture")
        let endpoint = "https://cloud.example.test/v1"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local", endpoint: endpoint, credentialReference: "")
        let key = scope.key(agentID: agent.id, taskID: UUID())
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = try CloudRunRecoveryStore(rootURL: root)
        _ = try store.importPreferences([key: "process-run"])
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let lock = root.appending(path: ".cloud-run-recovery/lease.\(hash)"), marker = root.appending(path: "lock-ready")
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", lock.path, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        let blockedTransport = AppCloudLaunchTransport(agentID: agent.id)
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: blockedTransport)
        first.cloudAgentEndpoint = endpoint; first.cloudAgentCredentialReference = ""
        await first.bootstrap()
        await first.reloadAgentTasks()
        #expect(!first.agentAsyncTasks.contains(where: { $0.agentID == agent.id }))
        #expect(first.pendingCloudRecoveryRetryCount == 1)
        #expect(await blockedTransport.requests.isEmpty)
        #expect(try store.value(for: key) == "process-run")
        if mode == "account-aba" {
            await first.cancelAutoReviewApprovals(nextAccountID: "other-account")
            first.settings.accountScope = "other-account"
            await first.cancelAutoReviewApprovals(nextAccountID: "local")
            first.settings.accountScope = "local"
        } else if mode == "scope-aba" {
            first.settings.accountScope = "other-account"
            first.settings.accountScope = "local"
        } else if mode == "migration-conflict" {
            UserDefaults.standard.set("replacement-run", forKey: key)
            await first.reloadAgentTasks()
        }
        process.terminate()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        if mode != "release" {
            try await Task.sleep(for: .milliseconds(2_500))
            #expect(await blockedTransport.requests.isEmpty)
            #expect(try store.value(for: key) == "process-run")
            if mode == "migration-conflict" { #expect(UserDefaults.standard.string(forKey: key) == "replacement-run") }
        } else {
            while await blockedTransport.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(first.pendingCloudRecoveryRetryCount == 0)
            #expect(first.errorMessage == nil)
            #expect(await blockedTransport.requests.map(\.url.lastPathComponent) == ["process-run"])
            while try store.value(for: key) != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(try store.value(for: key) == nil)
        }
    }

    @Test @MainActor func completedImportedRunDoesNotRestartFromStalePreferences() async throws {
        let root = TestScratch.directory.appending(path: "cloud-import-receipt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Receipt fixture")
        let endpoint = "https://cloud.example.test/v1"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local", endpoint: endpoint, credentialReference: "")
        let key = scope.key(agentID: agent.id, taskID: UUID())
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = try CloudRunRecoveryStore(rootURL: root)
        _ = try store.importPreferences([key: "completed-run"])
        let lease = try #require(try store.claim(key: key, expectedRemoteID: "completed-run"))
        try store.finish(lease, clear: true)
        // A crash or another process can leave the old preference visible.
        UserDefaults.standard.set("completed-run", forKey: key)
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = endpoint; model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        #expect(await transport.requests.isEmpty)
        #expect(try store.value(for: key) == nil)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test @MainActor func changedLegacyPreferenceBlocksAutomaticRecovery() async throws {
        let root = TestScratch.directory.appending(path: "cloud-import-conflict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Conflict fixture")
        let endpoint = "https://cloud.example.test/v1"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local", endpoint: endpoint, credentialReference: "")
        let key = scope.key(agentID: agent.id, taskID: UUID())
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = try CloudRunRecoveryStore(rootURL: root)
        _ = try store.importPreferences([key: "original-run"])
        UserDefaults.standard.set("replacement-run", forKey: key)
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = endpoint; model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        #expect(await transport.requests.isEmpty)
        #expect(try store.value(for: key) == "original-run")
        #expect(UserDefaults.standard.string(forKey: key) == "replacement-run")
        #expect(model.errorMessage != nil)
    }

    @Test @MainActor func cloudRecoveryWaitsForTheMatchingRestoredAccount() async throws {
        let root = TestScratch.directory.appending(path: "cloud-account-restore-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Account fixture")
        let endpoint = "https://cloud.example.test/v1"
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        var settings = model.settings
        settings.accountScope = "unrestored-account"
        try JSONEncoder().encode(settings).write(to: root.appending(path: "settings.json"))
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "unrestored-account",
            endpoint: endpoint, credentialReference: "")
        let key = scope.key(agentID: agent.id, taskID: UUID())
        let store = try CloudRunRecoveryStore(rootURL: root)
        _ = try store.importPreferences([key: "account-run"])
        model.cloudAgentEndpoint = endpoint; model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        #expect(await transport.requests.isEmpty)
        #expect(try store.value(for: key) == "account-run")
        await model.launchAgentTask(kind: .cloud, agentID: agent.id, title: "manual", prompt: "start")
        #expect(await transport.requests.isEmpty)
        #expect(model.errorMessage != nil)
    }

    @Test @MainActor func legacyCloudRunRequiresFreshReviewBeforeItCanResume() async throws {
        let root = TestScratch.directory.appending(path: "cloud-legacy-review-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Legacy fixture")
        let legacyKey = "FiliconCloudAgentRun.\(agent.id.uuidString.lowercased())"
        UserDefaults.standard.set("legacy-run", forKey: legacyKey)
        let endpoint = "https://cloud.example.test/v1"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local",
            endpoint: endpoint, credentialReference: "")
        defer {
            UserDefaults.standard.removeObject(forKey: legacyKey)
            for entry in scope.entries(defaults: .standard) { UserDefaults.standard.removeObject(forKey: entry.key) }
        }
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = endpoint
        model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        #expect(await transport.requests.isEmpty)
        let candidate = try #require(model.legacyCloudRunCandidates.first(where: { $0.agentID == agent.id }))
        let oldReview = try #require(model.legacyCloudRunReview(for: candidate))
        model.cloudAgentEndpoint = "https://different.example/v1"
        await model.resumeReviewedLegacyCloudRun(oldReview)
        #expect(await transport.requests.isEmpty)
        #expect(UserDefaults.standard.string(forKey: legacyKey) == "legacy-run")
        model.cloudAgentEndpoint = endpoint
        let accountReview = try #require(model.legacyCloudRunReview(for: candidate))
        await model.cancelAutoReviewApprovals(nextAccountID: "other-account")
        model.settings.accountScope = "other-account"
        await model.cancelAutoReviewApprovals(nextAccountID: "local")
        model.settings.accountScope = "local"
        await model.resumeReviewedLegacyCloudRun(accountReview)
        #expect(await transport.requests.isEmpty)
        #expect(UserDefaults.standard.string(forKey: legacyKey) == "legacy-run")
        let changedValueReview = try #require(model.legacyCloudRunReview(for: candidate))
        UserDefaults.standard.set("replacement-run", forKey: legacyKey)
        await model.resumeReviewedLegacyCloudRun(changedValueReview)
        #expect(await transport.requests.isEmpty)
        #expect(UserDefaults.standard.string(forKey: legacyKey) == "replacement-run")
        UserDefaults.standard.set("legacy-run", forKey: legacyKey)
        await model.reloadAgentTasks()
        let fresh = try #require(model.legacyCloudRunCandidates.first(where: { $0.agentID == agent.id }))
        let review = try #require(model.legacyCloudRunReview(for: fresh))
        await model.resumeReviewedLegacyCloudRun(review)
        let deadline = ContinuousClock.now + .seconds(20)
        while (await transport.requests.isEmpty), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let requests = await transport.requests
        #expect(requests.count == 1 && requests.first?.method == .get && requests.first?.url.lastPathComponent == "legacy-run")
        #expect(UserDefaults.standard.string(forKey: legacyKey) == nil)
        for _ in 0..<500 {
            await model.reloadAgentTasks()
            if model.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .succeeded }))
    }

    @Test @MainActor func cloudConfigurationPersistsOnlyKeychainReference() async throws {
        let defaults = UserDefaults.standard
        let oldEndpoint = defaults.object(forKey: "FiliconCloudAgentEndpoint")
        let oldReference = defaults.object(forKey: "FiliconCloudAgentCredentialReference")
        let reference = "integration-\(UUID().uuidString.lowercased())"
        let secret = "bearer-\(UUID().uuidString)"
        let root = TestScratch.directory.appending(path: "filicon-cloud-config-\(UUID().uuidString)")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        defer {
            try? FileManager.default.removeItem(at: root)
            if let oldEndpoint { defaults.set(oldEndpoint, forKey: "FiliconCloudAgentEndpoint") }
            else { defaults.removeObject(forKey: "FiliconCloudAgentEndpoint") }
            if let oldReference { defaults.set(oldReference, forKey: "FiliconCloudAgentCredentialReference") }
            else { defaults.removeObject(forKey: "FiliconCloudAgentCredentialReference") }
        }
        await model.configureCloudAgents(
            endpoint: "https://127.0.0.1:9/v1", credentialReference: reference, bearer: secret
        )
        #expect(defaults.string(forKey: "FiliconCloudAgentEndpoint") == "https://127.0.0.1:9/v1")
        #expect(defaults.string(forKey: "FiliconCloudAgentCredentialReference") == reference)
        #expect(!defaults.dictionaryRepresentation().values.contains { ($0 as? String) == secret })
        let ref = CredentialRef(providerID: ProviderID(rawValue: "cloud-agent"), account: reference)
        #expect(try await model.credentials.value(for: ref) == secret)
        try await model.credentials.remove(ref)
    }

    @Test func cloudRuntimeFailsClosedAndNeverUsesProviderRuntime() async throws {
        let backend = CloudAgentBackend(configuration: nil, transport: AppCloudTransportProbe())
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: UUID())
        #expect(runtime.taskKind == .cloud)
        await #expect(throws: CloudAgentError.unconfigured) {
            try await runtime.run(prompt: "remote only", scope: .init())
        }
        #expect(await coordinator.state().isStartOutcomeUnknown == false)
    }

    @Test func disconnectedCloudStartWarnsThatTheRemoteIDIsUnknown() async throws {
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: AppCloudDisconnectedStartTransport())
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1",
            policy: .init(maximumConsecutiveDisconnects: 0), sleeper: FastCloudSleeper())
        let warning = AppCloudWarningProbe(), agentID = UUID()
        let key = "filicon-cloud-unknown-\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: agentID,
            recoveryKey: key, onStartOutcomeUnknown: { await warning.record() })
        await #expect(throws: CloudAgentError.disconnected) { try await runtime.run(prompt: "start", scope: .init()) }
        #expect(await warning.count == 1)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test func definitelyLocalCloudStartFailureRemovesItsPreparedMarker() async throws {
        let root = TestScratch.directory.appending(path: "cloud-local-start-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "local-\(UUID())"
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        let warning = AppCloudWarningProbe()
        let coordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: nil, transport: AppCloudTransportProbe()),
            agentID: "agent-1", sleeper: FastCloudSleeper(),
            onStartPrepared: { try store.prepareStart($0, using: lease) },
            onStartDefinitelyLocal: { try store.discardPreparedStart($0, using: lease) },
            onStarted: { id, request in try store.recordStarted(id, requestID: request, using: lease) })
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: UUID(),
            recoveryKey: key, recoveryStore: store, initialLease: lease, onStartOutcomeUnknown: { await warning.record() })
        await #expect(throws: CloudAgentError.unconfigured) { try await runtime.run(prompt: "start", scope: .init()) }
        #expect(try store.pendingStarts(prefix: key).isEmpty)
        #expect(await warning.count == 0)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func unknownCloudStartSurvivesRestartForExplicitReview() async throws {
        let root = TestScratch.directory.appending(path: "cloud-unconfirmed-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Unconfirmed fixture")
        let endpoint = "https://cloud.example.test/v1", secretPrompt = "FAKE_PRIVATE_PROMPT_\(UUID())"
        let transport = AppCloudRejectedStartTransport()
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        first.cloudAgentEndpoint = ""; first.cloudAgentCredentialReference = ""
        await first.bootstrap()
        first.cloudAgentEndpoint = endpoint
        await first.launchAgentTask(kind: .cloud, agentID: agent.id, title: "Start", prompt: secretPrompt)
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            await first.reloadAgentTasks()
            if first.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .failed }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(first.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .failed }))
        let requests = await transport.requests
        #expect(requests.count == 1)
        let requestID = try #require(requests.first?.idempotencyKey)
        let store = try CloudRunRecoveryStore(rootURL: root)
        let pending = try store.pendingStarts(prefix: "FiliconCloudAgentRun.v3.")
        #expect(Array(pending.values) == [requestID])
        for name in ["runs.sqlite", "runs.sqlite-wal"] {
            let file = root.appending(path: ".cloud-run-recovery/\(name)")
            if let data = try? Data(contentsOf: file) { #expect(data.range(of: Data(secretPrompt.utf8)) == nil) }
        }
        let nextTransport = AppCloudLaunchTransport(agentID: agent.id)
        let second = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: nextTransport)
        second.cloudAgentEndpoint = endpoint; second.cloudAgentCredentialReference = ""
        await second.bootstrap()
        #expect(await nextTransport.requests.isEmpty)
        let blocked = await second.launchAgentTask(kind: .cloud, agentID: agent.id, title: "Blocked duplicate", prompt: "start again")
        #expect(!blocked)
        #expect(await nextTransport.requests.isEmpty)
        #expect(second.errorMessage != nil)
        let candidate = try #require(second.unconfirmedCloudStartCandidates.first(where: { $0.requestID == requestID }))
        let stale = try #require(second.unconfirmedCloudStartReview(for: candidate))
        await second.cancelAutoReviewApprovals(nextAccountID: "other-account")
        second.settings.accountScope = "other-account"
        await second.cancelAutoReviewApprovals(nextAccountID: "local")
        second.settings.accountScope = "local"
        await second.acknowledgeReviewedCloudStart(stale)
        #expect(try store.pendingStarts(prefix: "FiliconCloudAgentRun.v3.").count == 1)
        let fresh = try #require(second.unconfirmedCloudStartCandidates.first(where: { $0.requestID == requestID }))
        let review = try #require(second.unconfirmedCloudStartReview(for: fresh))
        await second.acknowledgeReviewedCloudStart(review)
        #expect(try store.pendingStarts(prefix: "FiliconCloudAgentRun.v3.").isEmpty)
        #expect(await nextTransport.requests.isEmpty)
        let launched = await second.launchAgentTask(kind: .cloud, agentID: agent.id, title: "Reviewed start", prompt: "start again")
        #expect(launched)
        while await nextTransport.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await nextTransport.requests.count == 1)
        while ContinuousClock.now < deadline {
            await second.reloadAgentTasks()
            if second.agentAsyncTasks.contains(where: { $0.title == "Reviewed start" && $0.status == .succeeded }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(second.agentAsyncTasks.contains(where: { $0.title == "Reviewed start" && $0.status == .succeeded }))
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func pendingCloudStartBecomesReviewableAfterItsOwnerReleasesIt() async throws {
        let root = TestScratch.directory.appending(path: "cloud-pending-refresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Pending fixture")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.cloudAgentEndpoint = ""; model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        let endpoint = "https://cloud.example.test/v1"
        model.cloudAgentEndpoint = endpoint
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local", endpoint: endpoint, credentialReference: "")
        let key = scope.key(agentID: agent.id, taskID: UUID()), requestID = UUID()
        let store = try CloudRunRecoveryStore(rootURL: root)
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        try store.prepareStart(requestID, using: lease)
        await model.reloadAgentTasks()
        let candidate = try #require(model.unconfirmedCloudStartCandidates.first(where: { $0.requestID == requestID }))
        #expect(model.unconfirmedCloudStartReview(for: candidate) == nil)
        let probe = CloudPendingRefreshProbe()
        let subscription = model.$unconfirmedCloudStartCandidates.dropFirst().sink { _ in probe.count += 1 }
        defer { subscription.cancel() }
        try store.finish(lease, clear: false)
        let deadline = ContinuousClock.now + .seconds(10)
        while probe.count == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.count > 0)
        #expect(model.unconfirmedCloudStartReview(for: candidate) != nil)
    }

    @Test @MainActor func unconfirmedStartCanBeReviewedWithoutTheOldCredential() async throws {
        let root = TestScratch.directory.appending(path: "cloud-pending-missing-credential-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Credential fixture")
        let endpoint = "https://cloud.example.test/v1", reference = "missing-\(UUID())"
        let scope = AppCloudRecoveryScope(root: root.standardizedFileURL.path, accountID: "local", endpoint: endpoint,
            credentialReference: reference, credentialBinding: String(repeating: "a", count: 64))
        let store = try CloudRunRecoveryStore(rootURL: root), key = scope.key(agentID: agent.id, taskID: UUID()), requestID = UUID()
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        try store.prepareStart(requestID, using: lease)
        try store.finish(lease, clear: false)
        let transport = AppCloudLaunchTransport(agentID: agent.id)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = endpoint; model.cloudAgentCredentialReference = reference
        await model.bootstrap()
        #expect(!model.cloudRecoveryCredentialAvailable)
        let candidate = try #require(model.unconfirmedCloudStartCandidates.first(where: { $0.requestID == requestID }))
        let review = try #require(model.unconfirmedCloudStartReview(for: candidate))
        await model.acknowledgeReviewedCloudStart(review)
        #expect(try store.pendingStarts(prefix: scope.pendingScopePrefix).isEmpty)
        #expect(await transport.requests.isEmpty)
    }

    @Test func persistedRemoteRunResumesAndCancellationReachesRemote() async throws {
        let agentID = UUID()
        let key = "FiliconCloudAgentRun.\(agentID.uuidString.lowercased())"
        UserDefaults.standard.set("remote-1", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudTransportProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(
            backend: backend, agentID: "agent-1",
            policy: .init(deadline: 2, initialDelay: 0.01, maximumDelay: 0.01), sleeper: FastCloudSleeper()
        )
        let runtime = AppCloudTaskRuntime(
            runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "remote-1"), agentID: agentID
        )
        let task = Task { try await runtime.run(prompt: "ignored on resume", scope: SubagentExecutionScope()) }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await transport.captured().contains(where: { $0.method == .get })), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let started = await transport.captured().contains(where: { $0.method == .get })
        try #require(started, "The resumed run must begin polling before it can be interrupted")
        await runtime.interrupt(reason: "test cancellation")
        _ = try? await task.value
        let requests = await transport.captured()
        #expect(requests.contains { $0.method == .get && $0.url.path.hasSuffix("/runs/remote-1") })
        #expect(requests.contains { $0.method == .post && $0.url.path.hasSuffix("/runs/remote-1/cancel") })
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledCloudRunCannotRestoreAStaleObservedID() async throws {
        let agentID = UUID(), key = "FiliconCloudAgentRun.\(agentID.uuidString.lowercased())"
        UserDefaults.standard.set("remote-1", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudBlockedPollTransport(), gate = AppCloudObservationGate()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1",
            policy: .init(deadline: 30, initialDelay: 0.01, maximumDelay: 0.01), sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "remote-1"),
            agentID: agentID, beforeObservationCommit: { await gate.pause() }, afterObservationCommit: { await gate.markFinished() })
        let task = Task { try await runtime.run(prompt: "ignored", scope: SubagentExecutionScope()) }
        defer { task.cancel(); Task { await gate.release(); try? await transport.releasePoll() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if await gate.entered, await transport.pollIsWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await gate.entered)
        try #require(await transport.pollIsWaiting)
        await runtime.interrupt(reason: "test cancellation")
        #expect(UserDefaults.standard.string(forKey: key) == nil)
        await gate.release()
        while !(await gate.finished), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.finished)
        #expect(UserDefaults.standard.string(forKey: key) == nil)
        try await transport.releasePoll()
        _ = try? await task.value
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func unconfirmedCloudCancellationPreservesTheRemoteID() async throws {
        let agentID = UUID(), key = "FiliconCloudAgentRun.\(agentID.uuidString.lowercased())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudBlockedPollTransport(runID: "unconfirmed-run", cancelFails: true), warning = AppCloudWarningProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1",
            policy: .init(deadline: 30, initialDelay: 0.01, maximumDelay: 0.01), sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "unconfirmed-run"),
            agentID: agentID, onCancellationUnconfirmed: { await warning.record() })
        let task = Task { try await runtime.run(prompt: "ignored", scope: .init()) }
        defer { task.cancel(); Task { try? await transport.releasePoll() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await transport.pollIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.pollIsWaiting)
        await runtime.interrupt(reason: "test cancellation")
        #expect(UserDefaults.standard.string(forKey: key) == "unconfirmed-run")
        #expect(await warning.count == 1)
        try await transport.releasePoll()
        _ = try? await task.value
        #expect(UserDefaults.standard.string(forKey: key) == "unconfirmed-run")
    }

    @Test(arguments: ["failure", "running", "stale", "wrong-agent", "cancelled", "start-failure"])
    func cancellingBeforeStartResponsePreservesUnconfirmedRemoteRuns(mode: String) async throws {
        let agentID = UUID(), key = "filicon-cloud-late-start-\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudBlockedStartTransport(mode: mode), warning = AppCloudWarningProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: agentID,
            recoveryKey: key, onCancellationUnconfirmed: { await warning.record() },
            onStartOutcomeUnknown: { await warning.record() })
        let task = Task { try await runtime.run(prompt: "start", scope: .init()) }
        defer { task.cancel(); Task { try? await transport.releaseStart() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await transport.startIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.startIsWaiting)
        task.cancel()
        await runtime.interrupt(reason: "cancel while starting")
        #expect(await warning.count == 0)
        if mode == "failure" {
            let duplicateTransport = AppCloudTransportProbe()
            let duplicateCoordinator = CloudAgentRunCoordinator(
                backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: duplicateTransport),
                agentID: "agent-1", sleeper: FastCloudSleeper())
            let duplicate = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: duplicateCoordinator),
                agentID: agentID, recoveryKey: key)
            await #expect(throws: CancellationError.self) { try await duplicate.run(prompt: "duplicate", scope: .init()) }
            #expect(await duplicateTransport.captured().isEmpty)
        }
        try await transport.releaseStart()
        #expect(try await task.value == .interrupted)
        let requests = await transport.requests
        if mode == "start-failure" {
            #expect(requests.count == 1)
            #expect(UserDefaults.standard.string(forKey: key) == nil)
            #expect(await warning.count == 1)
        } else {
            #expect(requests.count == 2 && requests.last?.url.path.hasSuffix("/cancel") == true)
            #expect(await transport.cancellationTaskWasCancelled == false)
            #expect(UserDefaults.standard.string(forKey: key) == (mode == "cancelled" ? nil : "late-start-run"))
            #expect(await warning.count == (mode == "cancelled" ? 0 : 1))
        }
    }

    @Test(.timeLimit(.minutes(1))) func lateStartKeepsOwnershipWhileRemoteCancellationIsPending() async throws {
        let agentID = UUID(), key = "filicon-cloud-late-cancellation-\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let gate = AppCloudObservationGate(), warning = AppCloudWarningProbe()
        let transport = AppCloudBlockedStartTransport(mode: "failure", cancelGate: gate)
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let coordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport),
            agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: agentID,
            recoveryKey: key, onCancellationUnconfirmed: { await warning.record() })
        let task = Task { try await runtime.run(prompt: "start", scope: .init()) }
        defer { task.cancel(); Task { await gate.release(); try? await transport.releaseStart() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await transport.startIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.startIsWaiting)
        task.cancel()
        await runtime.interrupt(reason: "cancel while starting")
        try await transport.releaseStart()
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        while UserDefaults.standard.string(forKey: key) != "late-start-run", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(UserDefaults.standard.string(forKey: key) == "late-start-run")
        let duplicateTransport = AppCloudTransportProbe()
        let duplicate = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: duplicateTransport),
            agentID: "agent-1", sleeper: FastCloudSleeper())), agentID: agentID, recoveryKey: key)
        await #expect(throws: CancellationError.self) { try await duplicate.run(prompt: "duplicate", scope: .init()) }
        #expect(await duplicateTransport.captured().isEmpty)
        await gate.release()
        #expect(try await task.value == .interrupted)
        #expect(UserDefaults.standard.string(forKey: key) == "late-start-run")
        #expect(await warning.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func oldCloudCancellationCannotClearANewerRun() async throws {
        let agentID = UUID(), oldKey = "FiliconCloudAgentRun.\(agentID.uuidString.lowercased())"
        let key = "filicon-cloud-new-\(UUID())"
        defer { UserDefaults.standard.removeObject(forKey: oldKey); UserDefaults.standard.removeObject(forKey: key) }
        let cancelGate = AppCloudObservationGate()
        let oldTransport = AppCloudBlockedPollTransport(runID: "old-run", cancelGate: cancelGate)
        let newTransport = AppCloudBlockedPollTransport(runID: "new-run")
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        func makeRuntime(_ transport: AppCloudBlockedPollTransport, runID: String, recoveryKey: String) -> AppCloudTaskRuntime {
            let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
            let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1",
                policy: .init(deadline: 30, initialDelay: 0.01, maximumDelay: 0.01), sleeper: FastCloudSleeper())
            return AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: runID),
                agentID: agentID, recoveryKey: recoveryKey)
        }
        let old = makeRuntime(oldTransport, runID: "old-run", recoveryKey: oldKey)
        let newer = makeRuntime(newTransport, runID: "new-run", recoveryKey: key)
        let oldTask = Task { try await old.run(prompt: "old", scope: .init()) }
        defer { oldTask.cancel(); Task { await cancelGate.release(); try? await oldTransport.releasePoll(); try? await newTransport.releasePoll() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await oldTransport.pollIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await oldTransport.pollIsWaiting)
        let cancel = Task { await old.interrupt(reason: "old cancellation") }
        while !(await cancelGate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await cancelGate.entered)
        try await oldTransport.releasePoll()
        _ = try? await oldTask.value
        let newTask = Task { try await newer.run(prompt: "new", scope: .init()) }
        defer { newTask.cancel() }
        while UserDefaults.standard.string(forKey: key) != "new-run", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(UserDefaults.standard.string(forKey: key) == "new-run")
        await cancelGate.release()
        await cancel.value
        #expect(UserDefaults.standard.string(forKey: key) == "new-run")
        await newer.interrupt(reason: "test cleanup")
        try await newTransport.releasePoll()
        _ = try? await newTask.value
    }

    @Test func cloudRuntimeInterruptedBeforeStartDoesNotTouchAnotherRun() async throws {
        let agentID = UUID(), key = "FiliconCloudAgentRun.\(agentID.uuidString.lowercased())"
        UserDefaults.standard.set("other-run", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudTransportProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: agentID)
        await runtime.interrupt(reason: "cancel before start")
        await #expect(throws: CancellationError.self) { try await runtime.run(prompt: "must not run", scope: .init()) }
        #expect(await transport.captured().isEmpty)
        #expect(UserDefaults.standard.string(forKey: key) == "other-run")
    }

    @Test func aStaleCloudRecoveryCannotStartOrClearItsReplacement() async throws {
        let agentID = UUID(), key = "filicon-cloud-stale-\(UUID())"
        UserDefaults.standard.set("replacement-run", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let transport = AppCloudTransportProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport)
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "old-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "old-run")
        await #expect(throws: CancellationError.self) { try await runtime.run(prompt: "ignored", scope: .init()) }
        #expect(await transport.captured().isEmpty)
        #expect(UserDefaults.standard.string(forKey: key) == "replacement-run")
    }

    @Test func aConfirmedRemoteFailureRetiresItsRecoverySlot() async throws {
        let agentID = UUID(), key = "filicon-cloud-failed-\(UUID())"
        UserDefaults.standard.set("failed-run", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let backend = CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: AppCloudFailedTransport())
        let coordinator = CloudAgentRunCoordinator(backend: backend, agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "failed-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "failed-run")
        await #expect(throws: CloudAgentError.remoteFailed("fixture failure")) {
            try await runtime.run(prompt: "ignored", scope: .init())
        }
        #expect(UserDefaults.standard.string(forKey: key) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func oneRecoverySlotCannotBeAttachedTwice() async throws {
        let agentID = UUID(), key = "filicon-cloud-single-owner-\(UUID())"
        UserDefaults.standard.set("shared-run", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let firstTransport = AppCloudBlockedPollTransport(runID: "shared-run")
        let secondTransport = AppCloudTransportProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let firstCoordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: firstTransport),
            agentID: "agent-1", sleeper: FastCloudSleeper())
        let secondCoordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: secondTransport),
            agentID: "agent-1", sleeper: FastCloudSleeper())
        let first = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: firstCoordinator, resumeRemoteRunID: "shared-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "shared-run")
        let second = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: secondCoordinator, resumeRemoteRunID: "shared-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "shared-run")
        let task = Task { try await first.run(prompt: "ignored", scope: .init()) }
        defer { task.cancel(); Task { try? await firstTransport.releasePoll() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await firstTransport.pollIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await firstTransport.pollIsWaiting)
        await #expect(throws: CancellationError.self) { try await second.run(prompt: "ignored", scope: .init()) }
        #expect(await secondTransport.captured().isEmpty)
        #expect(UserDefaults.standard.string(forKey: key) == "shared-run")
        await first.interrupt(reason: "test cleanup")
        try await firstTransport.releasePoll()
        _ = try? await task.value
    }

    @Test(.timeLimit(.minutes(1))) func durableRecoverySlotCannotBeAttachedByAnotherStore() async throws {
        let root = TestScratch.directory.appending(path: "cloud-durable-owner-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let firstStore = try CloudRunRecoveryStore(rootURL: root), secondStore = try CloudRunRecoveryStore(rootURL: root)
        let agentID = UUID(), key = "durable-cloud-\(UUID())"
        _ = try firstStore.importPreferences([key: "shared-run"])
        let firstTransport = AppCloudBlockedPollTransport(runID: "shared-run")
        let secondTransport = AppCloudTransportProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let first = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: firstTransport),
            agentID: "agent-1", sleeper: FastCloudSleeper()), resumeRemoteRunID: "shared-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "shared-run", recoveryStore: firstStore)
        let second = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: secondTransport),
            agentID: "agent-1", sleeper: FastCloudSleeper()), resumeRemoteRunID: "shared-run"),
            agentID: agentID, recoveryKey: key, expectedStoredRunID: "shared-run", recoveryStore: secondStore)
        let task = Task { try await first.run(prompt: "ignored", scope: .init()) }
        defer { task.cancel(); Task { try? await firstTransport.releasePoll() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await firstTransport.pollIsWaiting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await firstTransport.pollIsWaiting)
        await #expect(throws: CancellationError.self) { try await second.run(prompt: "ignored", scope: .init()) }
        #expect(await secondTransport.captured().isEmpty)
        #expect(try secondStore.value(for: key) == "shared-run")
        await first.interrupt(reason: "test cleanup")
        try await firstTransport.releasePoll()
        _ = try? await task.value
        #expect(try secondStore.value(for: key) == nil)
    }

    @Test func revokedCloudStartPreservesItsDurableRunWithoutSendingRequests() async throws {
        let root = TestScratch.directory.appending(path: "cloud-revoked-start-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "revoked-\(UUID())"
        _ = try store.importPreferences([key: "saved-run"])
        let transport = AppCloudTransportProbe(), endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let coordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport),
            agentID: "agent-1", sleeper: FastCloudSleeper())
        let lease = try #require(try store.claim(key: key, expectedRemoteID: "saved-run"))
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator, resumeRemoteRunID: "saved-run"),
            agentID: UUID(), recoveryKey: key, expectedStoredRunID: "saved-run", recoveryStore: store,
            initialLease: lease, beforeRemoteStart: { false })
        await #expect(throws: CancellationError.self) { try await runtime.run(prompt: "ignored", scope: .init()) }
        #expect(await transport.captured().isEmpty)
        #expect(try store.value(for: key) == "saved-run")
        let next = try #require(try store.claim(key: key, expectedRemoteID: "saved-run"))
        try store.finish(next, clear: true)
    }

    @Test(.timeLimit(.minutes(1))) func cloudRecoveryWriteFailureCancelsRemoteAndWarns() async throws {
        let root = TestScratch.directory.appending(path: "cloud-write-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), gate = AppCloudObservationGate(), warning = AppCloudWarningProbe()
        let transport = AppCloudTransportProbe(), endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let coordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport),
            agentID: "agent-1", sleeper: FastCloudSleeper())
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: UUID(),
            recoveryKey: "write-failure-\(UUID())", recoveryStore: store,
            beforeObservationCommit: { await gate.pause() }, onRecoveryFailure: { _ in await warning.record() })
        let task = Task { try await runtime.run(prompt: "start", scope: .init()) }
        defer { task.cancel(); Task { await gate.release() } }
        let deadline = ContinuousClock.now + .seconds(20)
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await gate.entered)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('DROP TABLE cloud_runs'); c.commit()",
            root.appending(path: ".cloud-run-recovery/runs.sqlite").path]
        try process.run()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning && process.terminationStatus == 0)
        await gate.release()
        _ = try? await task.value
        #expect(await warning.count == 1)
        #expect(await transport.captured().contains(where: { $0.url.path.hasSuffix("/cancel") }))
    }

    @Test(arguments: [false, true]) func failedImmediateStartReceiptReportsRemoteIDAndCancels(cancelFails: Bool) async throws {
        let root = TestScratch.directory.appending(path: "cloud-start-write-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "start-failure-\(UUID())"
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        let transport = AppCloudStartStorageFailureTransport(root: root, cancelFails: cancelFails), probe = AppCloudRecoveryIDProbe()
        let endpoint = try CloudAgentEndpoint(URL(string: "https://cloud.example.test/v1")!)
        let coordinator = CloudAgentRunCoordinator(
            backend: CloudAgentBackend(configuration: .init(endpoint: endpoint), transport: transport),
            agentID: "agent-1", sleeper: FastCloudSleeper(),
            onStartPrepared: { try store.prepareStart($0, using: lease) },
            onStartDefinitelyLocal: { try store.discardPreparedStart($0, using: lease) },
            onStarted: { id, requestID in try store.recordStarted(id, requestID: requestID, using: lease) })
        let runtime = AppCloudTaskRuntime(runtime: CloudAgentRuntime(coordinator: coordinator), agentID: UUID(),
            recoveryKey: key, recoveryStore: store, initialLease: lease,
            onRecoveryFailure: { id in await probe.record(id) })
        await #expect(throws: CloudAgentError.recoveryPersistence("start-write-run")) { try await runtime.run(prompt: "start", scope: .init()) }
        #expect(await probe.ids == ["start-write-run"])
        let requests = await transport.requests
        #expect(requests.count == 2 && requests.last?.url.path.hasSuffix("/cancel") == true)
        let repair = Process()
        repair.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        repair.arguments = ["-c", "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute('CREATE TABLE cloud_runs(key TEXT PRIMARY KEY NOT NULL, remote_id TEXT NOT NULL) STRICT'); c.commit()",
            root.appending(path: ".cloud-run-recovery/runs.sqlite").path]
        try repair.run()
        let deadline = ContinuousClock.now + .seconds(10)
        while repair.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!repair.isRunning && repair.terminationStatus == 0)
        #expect(try store.pendingStarts(prefix: key).count == 1)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func appHistoryRetainsIDWhenImmediateRecoveryWriteFails() async throws {
        let root = TestScratch.directory.appending(path: "cloud-app-start-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Failure fixture")
        let transport = AppCloudStartStorageFailureTransport(root: root, cancelFails: false,
            agentID: agent.id.uuidString.lowercased(), terminal: true)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, cloudAgentTransportOverride: transport)
        model.cloudAgentEndpoint = ""; model.cloudAgentCredentialReference = ""
        await model.bootstrap()
        model.cloudAgentEndpoint = "https://cloud.example.test/v1"
        await model.launchAgentTask(kind: .cloud, agentID: agent.id, title: "Cloud failure", prompt: "start")
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            await model.reloadAgentTasks()
            if model.agentAsyncTasks.contains(where: { $0.agentID == agent.id && $0.status == .failed }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let failure = try #require(model.agentAsyncTasks.first(where: { $0.agentID == agent.id && $0.status == .failed }))
        #expect(failure.result?.contains("start-write-run") == true)
        #expect(await transport.requests.count == 1)
    }

    @Test func attachmentReferenceIsAddedOnlyAfterMessagePersistenceAndRemovedWithMessage() async throws {
        let root = TestScratch.directory.appending(path: "filicon-app-lifecycle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let staged = try await lifecycle.stage(data: Data("bytes".utf8), filename: "note.txt", declaredMIMEType: "text/plain")
        var conversation = Conversation()
        let message = ChatMessage(role: .user, text: "attached", attachments: [staged.metadata])
        conversation.messages = [message]
        try await store.save([conversation])
        let owner = AttachmentReferenceOwner(conversationID: conversation.id, messageID: message.id)
        #expect(try await references.references(owner: owner).isEmpty)
        _ = try await lifecycle.commit(staged, to: owner)
        #expect(try await references.references(owner: owner).map(\.blobID) == [staged.metadata.id])
        conversation.messages = []
        try await store.save([conversation])
        try await lifecycle.removeReferences(owner: owner)
        #expect(try await references.references(owner: owner).isEmpty)
    }

    @Test @MainActor func transcriptUsesSharedProductionControllerAndBareLinksStayBounded() {
        let first = RichMarkdownView.transcript(source: "https://one.example https://two.example https://three.example https://four.example")
        let second = RichMarkdownView.transcript(source: "https://one.example")
        #expect(first.maximumMetadataCards == 3)
        #expect(first.metadataController != nil)
        #expect(second.metadataController != nil)
        #expect(RichMarkdownProjection.make(source: first.source).safeHTTPLinks(maximum: 3).count == 3)
        let excluded = RichMarkdownProjection.make(source: "```\nhttps://code.example\n```\n`https://inline-code.example`\n\\(https://math.example\\)")
        #expect(excluded.safeHTTPLinks(maximum: 3).isEmpty)
    }

    @Test func metadataControllerPropagatesRendererCancellation() async {
        let controller = RichLinkMetadataController { _ in
            try await Task.sleep(for: .seconds(30))
            return .init(url: URL(string: "https://never.example")!, title: "Never")
        }
        let task = Task { try await controller.load(URL(string: "https://cancel.example")!) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
