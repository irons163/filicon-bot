import CryptoKit
import CustomDump
import Foundation
import Testing
@testable import FiliconAutomations

private final class CIURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: (@Sendable (URLRequest) async throws -> (HTTPURLResponse, Data))?
    private var operation: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        operation = Task {
            do {
                let handler = try #require(Self.respond)
                let (response, data) = try await handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() { operation?.cancel() }
}

private actor CIRequestRecorder {
    var requests: [URLRequest] = []
    func record(_ request: URLRequest) -> Int { requests.append(request); return requests.count }
    func clear() { requests = [] }
}
private actor CIEventRecorder {
    var events: [AutomationEvent] = []
    func append(_ event: AutomationEvent) { events.append(event) }
}
private actor CIDeliveryStateSwitch {
    private var state: CIFollowUpDeliveryState = .retained
    func value() -> CIFollowUpDeliveryState {
        let current = state
        if case .consumed = current { state = .retained }
        return current
    }
    func acknowledge() { state = .consumed }
}
private actor CIGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
private actor CISecrets: AutomationIngressSecretProvider {
    let signing = Data("ci-signing-fixture".utf8)
    var reads: [String] = []
    func secret(for reference: String) async throws -> Data {
        reads.append(reference)
        return reference == "signing" ? signing : Data("ci-read-fixture".utf8)
    }
}
private struct CIExecutor: AutomationExecutor {
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        #expect(events.count == 1)
        #expect(!prompt.contains("ci-read-fixture"))
        return .init(detail: "Only a fake executor ran")
    }
}

private actor CIContextControlledExecutor: AutomationExecutor {
    enum Failure: Error { case unavailable }
    private var available = true
    private var disableAfterFirstLookup = true
    func setAvailable(_ value: Bool) { available = value }
    func spendGuardContext(for automation: Automation) async throws -> AutomationSpendGuardContext {
        guard available else { throw Failure.unavailable }
        if disableAfterFirstLookup { disableAfterFirstLookup = false; available = false }
        return .init()
    }
    func execute(automation: Automation, prompt: String, events: [AutomationEvent]) async throws -> AutomationExecutionResult {
        .init(detail: "Only a fake executor ran")
    }
}

private actor CIFollowUpPreflight {
    private var failures: Int
    private(set) var calls = 0
    init(failures: Int) { self.failures = failures }
    func check() -> Bool {
        calls += 1
        guard failures > 0 else { return true }
        failures -= 1
        return false
    }
}

private final class CIFollowUpClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 3_000)
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

@Suite("Verified aggregate GitHub CI ingress", .serialized, .timeLimit(.minutes(1)))
struct GitHubCIVerificationTests {
    private let sha = String(repeating: "a", count: 40)
    private let now = Date(timeIntervalSince1970: 3_000)
    private func configuration() throws -> GitHubCIConfiguration {
        try .init(repository: "Example/Project", branch: "feature/ci", tokenReference: "read")
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [CIURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func request(route: AutomationIngressRoute, kind: String = "workflow_run", id: String = "delivery",
                         change: (inout [String: Any]) -> Void = { _ in }) throws -> AutomationHTTPRequest {
        var body: [String: Any] = ["repository": ["full_name": "example/project"], "action": "completed",
            "sender": ["login": "actor"], "fixtureDelivery": id, "state": "success", "sha": sha,
            kind: ["event": "push", "status": "completed", "conclusion": "success", "head_sha": sha,
                   "head_branch": "feature/ci", "head_repository": ["full_name": "example/project"]]]
        change(&body)
        let bytes = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let signature = HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: Data("ci-signing-fixture".utf8)))
            .map { String(format: "%02x", $0) }.joined()
        return .init(method: "POST", path: route.path,
            headers: ["content-type": "application/json", "x-github-event": kind, "x-github-delivery": id,
                      "x-hub-signature-256": "sha256=" + signature], body: bytes)
    }
    private func fields(_ event: AutomationEvent) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: event.payloadJSON) as? [String: Any])
    }
    private func stub(recorder: CIRequestRecorder, mode: String = "pass", gate: CIGate? = nil, gateIndex: Int = 1) {
        let sha = sha
        CIURLProtocol.respond = { request in
            let index = await recorder.record(request)
            #expect(request.httpMethod == "GET")
            #expect(request.url?.host == "api.github.com" && request.url?.scheme == "https")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ci-read-fixture")
            #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
            if index == gateIndex, let gate { await gate.wait() }
            let url = try #require(request.url), path = url.path
            let suite: [String: Any] = ["id": 1, "head_sha": sha, "status": mode == "pending-suite" ? "in_progress" : "completed",
                "conclusion": mode == "startup-failure" ? "startup_failure" : ["failed-check", "failed-pending"].contains(mode) ? "failure" : "success",
                "latest_check_runs_count": mode == "suite-count" ? 2 : mode == "startup-failure" ? 0 : 1]
            var check: [String: Any] = ["name": mode == "required-late" && index < 9 || mode == "required-name-change" && index >= 6 || mode == "app-status-forgery" ? "other" : "build", "id": mode == "rerun" || mode == "changed" && index >= 5 ? 3 : 2, "head_sha": sha,
                "check_suite": ["id": 1], "status": ["pending-check", "pr-queued"].contains(mode) || ["pending-once", "pending-head", "pending-error"].contains(mode) && index < 5 || ["pending-twice", "pending-followup-error-once", "pending-followup-head"].contains(mode) && index < 9 ? "queued" : "completed",
                "conclusion": ["failed-check", "failed-pending", "pr-failed"].contains(mode) ? "failure" : mode == "neutral" ? "neutral" : "success",
                "app": ["id": mode == "wrong-app" || mode == "app-late" && index < 9 || mode == "app-change" && index >= 6 ? 999 : 123]]
            if mode == "missing-app" { check.removeValue(forKey: "app") }
            if mode == "bad-sha" { check["head_sha"] = String(repeating: "b", count: 40) }
            if mode == "unknown" { check["conclusion"] = "unknown" }
            var value: Any
            var headers: [String: String] = [:]
            if path.hasSuffix("/pulls/123") {
                value = ["number": 123, "state": mode == "pr-closed" ? "closed" : "open",
                    "base": ["ref": mode == "pr-base" ? "wrong" : "feature/ci", "repo": ["full_name": "example/project"]],
                    "head": ["sha": mode == "pr-moved" && index > 1 ? String(repeating: "b", count: 40) : sha,
                             "repo": ["full_name": mode == "pr-fork" ? "fork/project" : "example/project"]]]
            } else if path.contains("/rules/branches/") {
                let requiredName = mode == "automatic-missing" ? "not-reported" : "build"
                let appID = mode == "automatic-wrong-app" ? 999 : 123
                let required: [String: Any] = ["type": "required_status_checks", "ruleset_id": 42,
                    "parameters": ["required_status_checks": [["context": requiredName, "integration_id": appID]]]]
                if mode.hasPrefix("automatic-page"), url.query?.contains("page=2") != true {
                    let count = mode == "automatic-page-truncated" ? 99 : 100
                    value = (0..<count).map { ["type": "creation", "ruleset_id": $0] }
                    if mode != "automatic-page-overflow" {
                        let host = mode == "automatic-page-forged" ? "evil.invalid" : "api.github.com"
                        headers["Link"] = "<https://\(host)/repos/example/project/rules/branches/feature%2Fci?per_page=100&page=2>; rel=\"next\""
                    }
                } else {
                    value = [required]
                    if mode.hasPrefix("automatic-page") {
                        headers["Link"] = "<https://api.github.com/repos/example/project/rules/branches/feature%2Fci?per_page=100&page=1>; rel=\"prev\""
                    }
                }
            } else if path.contains("/branches/") {
                let appID = mode == "automatic-changed" && index >= 7 ? 999 : 123
                value = ["name": "feature/ci", "protected": true, "protection": ["enabled": true,
                    "required_status_checks": ["contexts": ["build"], "checks": [["context": "build", "app_id": appID]]]]]
            } else if path.contains("/git/ref/") {
                #expect(path == "/repos/example/project/git/ref/heads/feature/ci")
                value = ["ref": "refs/heads/feature/ci", "object": ["type": "commit",
                    "sha": mode == "old-head" || ["head-changed", "pending-head"].contains(mode) && index > 1 || mode == "pending-followup-head" && index >= 9 ? String(repeating: "b", count: 40) : sha]]
            } else if path.hasSuffix("/check-suites") {
                value = ["total_count": mode == "empty" ? 0 : 1, "check_suites": mode == "empty" ? [] : [suite]]
            } else if path.hasSuffix("/check-runs") {
                #expect(url.query == "per_page=100&filter=latest")
                value = ["total_count": mode == "overflow" ? 101 : mode == "truncated" ? 2 : ["empty", "startup-failure"].contains(mode) ? 0 : 1,
                         "check_runs": ["empty", "startup-failure"].contains(mode) ? [] : [check]]
            } else {
                #expect(path.hasSuffix("/status"))
                let state = ["pending-status", "failed-pending"].contains(mode) ? "pending" : ["failed-status", "same-named-status-failure"].contains(mode) ? "failure" : "success"
                let statuses: [[String: Any]] = ["pending-status", "failed-status", "failed-pending", "with-status", "duplicate-status", "same-named-status-failure", "app-status-forgery"].contains(mode)
                    ? [["id": 4, "context": ["same-named-status-failure", "app-status-forgery"].contains(mode) ? "build" : "external-ci", "state": state]] : []
                value = ["sha": sha, "repository": ["full_name": "example/project"],
                         "state": statuses.isEmpty ? "pending" : state,
                         "total_count": mode == "duplicate-status" ? 2 : statuses.count,
                         "statuses": mode == "duplicate-status" ? statuses + statuses : statuses]
            }
            let data = mode == "oversized" ? Data(repeating: 65, count: 1_048_577) : try JSONSerialization.data(withJSONObject: value)
            if mode == "next-page" { headers["Link"] = "<https://evil.invalid>; rel=\"next\"" }
            let code = mode == "http-error" || mode == "automatic-forbidden" && path.contains("/rules/branches/") || mode == "pending-error" && index >= 5 || mode == "pending-followup-error-once" && index == 9 ? 403 : mode == "redirect" ? 302 : 200
            return (try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: headers)), data)
        }
    }

    @Test(arguments: ["automatic-passing", "automatic-missing", "automatic-wrong-app", "automatic-changed", "automatic-forbidden"])
    func automaticRequiredChecksUseStableBranchAndRulesetPolicy(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci",
            tokenReference: "read", automaticRequiredChecks: true)
        expectNoDifference(try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONEncoder().encode(config)), config)
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = AutomationEvent(connectorID: route.id, kind: "github", externalEventID: "delivery",
            payloadJSON: Data(#"{"event":"unknown"}"#.utf8), occurredAt: now)
        if ["automatic-changed", "automatic-forbidden"].contains(mode) {
            await #expect(throws: GitHubCIVerificationError.response) {
                _ = try await GitHubCIVerifier(session: session()).verification(event: event, request: request,
                    configuration: config, token: "ci-read-fixture")
            }
        } else {
            let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request,
                configuration: config, token: "ci-read-fixture")
            #expect(result.verified == (mode == "automatic-passing"))
            #expect(result.pending == (mode != "automatic-passing"))
        }
        let requests = await recorder.requests
        #expect(requests.contains { $0.url?.path.contains("/rules/branches/") == true })
        #expect(requests.contains { $0.url?.path.contains("/branches/") == true && $0.url?.path.contains("/rules/") == false })
    }

    @Test(arguments: ["automatic-page", "automatic-page-forged", "automatic-page-truncated", "automatic-page-overflow"])
    func automaticRulesetPaginationRejectsIncompleteOrUntrustedLists(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci",
            tokenReference: "read", automaticRequiredChecks: true)
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = AutomationEvent(connectorID: route.id, kind: "github", externalEventID: "delivery",
            payloadJSON: Data(#"{"event":"unknown"}"#.utf8), occurredAt: now)
        if mode == "automatic-page" {
            let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request,
                configuration: config, token: "ci-read-fixture")
            #expect(result.verified)
            #expect(await recorder.requests.contains { $0.url?.query?.contains("page=2") == true })
        } else {
            await #expect(throws: GitHubCIVerificationError.response) {
                _ = try await GitHubCIVerifier(session: session()).verification(event: event, request: request,
                    configuration: config, token: "ci-read-fixture")
            }
            #expect(!(await recorder.requests).contains { $0.url?.host == "evil.invalid" })
        }
    }

    @Test func automaticPolicyRouteRejectsDowngradeAndMissingGuard() throws {
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read",
            automaticRequiredChecks: true)
        #expect(config.requiredCheckNames.isEmpty)
        #expect(config.requiredContexts?.contains(GitHubCIConfiguration.automaticChecksCompatibilityGuard) == true)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        fields.removeValue(forKey: "automaticRequiredChecks")
        let stale = try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(throws: GitHubCIVerificationError.requiredNames) { try stale.validate() }
        fields["automaticRequiredChecks"] = true
        fields.removeValue(forKey: "requiredContexts")
        let missing = try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(throws: GitHubCIVerificationError.requiredNames) { try missing.validate() }
    }

    @Test func pullRequestVerificationAppliesTargetBranchAutomaticPolicy() async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "automatic-pr")
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci",
            tokenReference: "read", pullRequestNumber: 123, automaticRequiredChecks: true)
        let route = AutomationIngressRoute(name: "PR CI", provider: .github, secretReference: "signing", githubCI: config)
        let event = AutomationEvent(connectorID: route.id, kind: "github", externalEventID: "delivery",
            payloadJSON: Data(#"{"event":"unknown"}"#.utf8), occurredAt: now)
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request(route: route, kind: "status"),
            configuration: config, token: "ci-read-fixture")
        #expect(result.verified)
        let payload = try fields(result.event)
        #expect(payload["event"] as? String == "pr-ci-passed")
        #expect(payload["pullRequestNumber"] as? Int == 123)
        let receipt = try #require(payload["ciVerification"] as? [String: Any])
        #expect(receipt["requiredPolicy"] as? String == "branch-protection-and-active-rulesets")
        #expect(receipt["scope"] as? String == "pr-head-reported-checks")
        let requests = await recorder.requests
        #expect(requests.contains { $0.url?.path.hasSuffix("/pulls/123") == true })
        #expect(requests.contains { $0.url?.path.hasSuffix("/rules/branches/feature/ci") == true })
    }

    @Test(arguments: ["build", "external-ci", "missing", "Build"])
    func configuredCheckNamesMustAppearInVerifiedSnapshots(name: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "with-status")
        defer { CIURLProtocol.respond = nil }
        let config = try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONSerialization.data(withJSONObject: [
            "repository": "example/project", "branch": "feature/ci", "tokenReference": "read", "requiredContexts": [name]
        ]))
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request,
            configuration: config, token: "ci-read-fixture")
        let present = name == "build" || name == "external-ci"
        expectNoDifference(result.pending, !present)
        expectNoDifference(try fields(result.event)["event"] as? String, present ? "ci-passed" : "unknown")
    }

    @Test func configuredNamesAreValidatedAndOldRoutesRemainReadable() throws {
        let old = Data(#"{"repository":"example/project","branch":"main","tokenReference":"read"}"#.utf8)
        let legacy = try JSONDecoder().decode(GitHubCIConfiguration.self, from: old)
        expectNoDifference(legacy.requiredCheckNames, [])
        let valid = try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read",
            requiredContexts: ["build / tests", "status, one"])
        expectNoDifference(try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONEncoder().encode(valid)), valid)
        for names in [[""], [" build"], ["name\nline"], ["duplicate", "duplicate"], [String(repeating: "x", count: 201)],
                      (0..<51).map { "check-\($0)" }] {
            #expect(throws: GitHubCIVerificationError.requiredNames) {
                try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read", requiredContexts: names)
            }
        }
    }

    @Test func appCheckConfigurationParsesStrictlyAndRoundTripsWithLegacyRoutes() throws {
        let old = try JSONDecoder().decode(GitHubCIConfiguration.self, from: Data(#"{"repository":"example/project","branch":"main","tokenReference":"read"}"#.utf8))
        #expect(old.appChecks.isEmpty)
        let parsed = try GitHubRequiredAppCheck.parse("123:build / tests\n456:lint:swift\n")
        expectNoDifference(parsed, [.init(name: "build / tests", appID: 123), .init(name: "lint:swift", appID: 456)])
        let configuration = try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read", requiredAppChecks: parsed)
        expectNoDifference(try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONEncoder().encode(configuration)), configuration)
        for invalid in ["0:build", "01:build", "-1:build", "abc:build", "9007199254740992:build", "123:", "123:build\n123:build", (0...50).map { "\($0 + 1):build" }.joined(separator: "\n")] {
            #expect(throws: GitHubCIVerificationError.requiredApps) { try GitHubRequiredAppCheck.parse(invalid) }
        }
        #expect(throws: GitHubCIVerificationError.requiredApps) {
            try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read", requiredAppChecks: [.init(name: "build\nother", appID: 123)])
        }
    }

    @Test(arguments: ["pr-pass", "pr-failed", "pr-queued", "pr-moved", "pr-closed", "pr-base", "pr-fork"])
    func pullRequestHeadCIRequiresOpenMatchingSameRepositoryPR(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredAppChecks: [.init(name: "build", appID: 123)], pullRequestNumber: 123)
        let route = AutomationIngressRoute(name: "PR CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route, kind: "status")
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        if ["pr-moved", "pr-closed", "pr-base", "pr-fork"].contains(mode) {
            await #expect(throws: GitHubCIVerificationError.response) {
                try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
            }
            return
        }
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        let fields = try fields(result.event)
        expectNoDifference(fields["event"] as? String, mode == "pr-queued" ? "unknown" : mode == "pr-failed" ? "pr-ci-failed" : "pr-ci-passed")
        #expect(result.pending == (mode == "pr-queued"))
        if !result.pending {
            #expect(fields["pullRequestNumber"] as? Int == 123)
            #expect((fields["ciVerification"] as? [String: Any])?["scope"] as? String == "pr-head-reported-checks")
            let trigger = PlatformAutomationTrigger.github(try .init(repo: "example/project", events: ["pr-ci-passed", "pr-ci-failed"], ciBranch: "feature/ci", ciPullRequestNumber: 123))
            #expect(trigger.matches(result.event))
            let wrongPR = PlatformAutomationTrigger.github(try .init(repo: "example/project", events: ["pr-ci-passed", "pr-ci-failed"], ciBranch: "feature/ci", ciPullRequestNumber: 124))
            #expect(!wrongPR.matches(result.event))
            let branch = PlatformAutomationTrigger.github(try .init(repo: "example/project", events: ["ci-passed", "ci-failed"], ciBranch: "feature/ci"))
            #expect(!branch.matches(result.event))
        }
    }

    @Test func pullRequestRouteSurvivesEncodingAndRejectsLegacyReaders() throws {
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read", pullRequestNumber: 123)
        #expect(config.requiredCheckNames.isEmpty)
        #expect(config.requiredContexts?.contains(GitHubCIConfiguration.pullRequestCompatibilityGuard) == true)
        expectNoDifference(try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONEncoder().encode(config)), config)
        for number in [0, -1, 2_147_483_648] {
            #expect(throws: GitHubCIVerificationError.pullRequest) {
                try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read", pullRequestNumber: number)
            }
        }
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        fields.removeValue(forKey: "pullRequestNumber")
        let stale = try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONSerialization.data(withJSONObject: fields))
        #expect(throws: GitHubCIVerificationError.pullRequest) { try stale.validate() }
    }

    @Test(arguments: ["pull_request", "push"])
    func pullRequestWorkflowNotificationsDoNotBecomeBranchCI(workflowKind: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pr-pass")
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read", pullRequestNumber: 123)
        let route = AutomationIngressRoute(name: "PR CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route) { body in
            var workflow = body["workflow_run"] as! [String: Any]
            workflow["event"] = workflowKind
            body["workflow_run"] = workflow
        }
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        expectNoDifference(try fields(result.event)["event"] as? String, workflowKind == "pull_request" ? "pr-ci-passed" : "unknown")
        if workflowKind == "push" { #expect(await recorder.requests.isEmpty) }
    }

    @Test func pendingPullRequestCheckResumesAfterListenerRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-pr-ci-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        var first: AutomationIngressController? = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        try await first?.start()
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read", pullRequestNumber: 123)
        let route = try #require(try await first?.saveRoute(.init(name: "PR CI", provider: .github, secretReference: "signing", githubCI: config)))
        await first?.setCIFollowUpDelayForTesting(.seconds(60))
        let response = try #require(await first?.process(request(route: route, kind: "status")))
        #expect(response.status == 202)
        first = nil
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        await restarted.setCIFollowUpDelayForTesting(.milliseconds(10))
        try await restarted.restoreIfNeeded(localNetworkOptIn: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await events.events.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let received = await events.events
        #expect(received.count == 2)
        let final = try fields(try #require(received.last))
        #expect(final["event"] as? String == "pr-ci-passed" && final["pullRequestNumber"] as? Int == 123)
        try await restarted.stop()
    }

    @Test(arguments: [false, true])
    func signedPullRequestCITriggersOnlyTheMatchingRoutine(automaticPolicy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-pr-ci-routine-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pr-pass")
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        func routine(_ name: String, events: [String], pr: Int?) throws -> Automation {
            .init(agentID: UUID(), name: name, prompt: "Inspect the verified result",
                trigger: .platform(.github(try .init(repo: "example/project", events: events, ciBranch: "feature/ci", ciPullRequestNumber: pr))))
        }
        let matching = try await service.save(routine("matching", events: ["pr-ci-passed"], pr: 123))
        let foreign = try await service.save(routine("other PR", events: ["pr-ci-passed"], pr: 124))
        let branch = try await service.save(routine("branch", events: ["ci-passed"], pr: nil))
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"), auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in
                _ = await service.fire(events: [event], executor: CIExecutor(), now: now)
                return true
            }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            pullRequestNumber: 123, automaticRequiredChecks: automaticPolicy)
        let route = try await host.saveRoute(.init(name: "PR CI", provider: .github, secretReference: "signing", githubCI: config))
        let response = await host.process(try request(route: route, kind: "status"))
        #expect(response.status == 202)
        #expect(await service.history(automationID: matching.id).count == 1)
        #expect(await service.history(automationID: foreign.id).isEmpty)
        #expect(await service.history(automationID: branch.id).isEmpty)
        #expect(await recorder.requests.contains { $0.url?.path.contains("/rules/branches/") == true } == automaticPolicy)
    }

    @Test func compatibilityGuardBlocksOlderReadersAndMissingAppRequirements() throws {
        let configuration = try GitHubCIConfiguration(repository: "example/project", branch: "main", tokenReference: "read",
            requiredContexts: ["build"], requiredAppChecks: [.init(name: "build", appID: 123)])
        let encoded = try JSONEncoder().encode(configuration)
        let guardValue = GitHubCIConfiguration.appCheckCompatibilityGuard
        #expect(configuration.requiredCheckNames == ["build"])
        #expect(configuration.requiredContexts?.contains(guardValue) == true)
        // This is the validation used by the previous name-based CI reader.
        struct OlderReader: Codable {
            let repository: String
            let branch: String
            let tokenReference: String
            let requiredContexts: [String]?
            var acceptsNames: Bool {
                let names = requiredContexts ?? []
                return names.count <= 50 && Set(names).count == names.count && names.allSatisfy {
                    !$0.isEmpty && $0.utf8.count <= 200 && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        && $0.rangeOfCharacter(from: .controlCharacters) == nil
                }
            }
        }
        let older = try JSONDecoder().decode(OlderReader.self, from: encoded)
        #expect(!older.acceptsNames)
        // An old writer loses the new field but preserves the old guard; the
        // current reader must reject this downgraded record too.
        let rewritten = try JSONEncoder().encode(older)
        let downgraded = try JSONDecoder().decode(GitHubCIConfiguration.self, from: rewritten)
        #expect(throws: GitHubCIVerificationError.requiredApps) { try downgraded.validate() }
        var withoutGuard = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        withoutGuard["requiredContexts"] = ["build"]
        let unguarded = try JSONDecoder().decode(GitHubCIConfiguration.self, from: JSONSerialization.data(withJSONObject: withoutGuard))
        #expect(throws: GitHubCIVerificationError.requiredApps) { try unguarded.validate() }
        expectNoDifference(try unguarded.addingMissingAppCheckGuard(), configuration)
    }

    @Test func startupPersistsGuardForRoutesCreatedByTheFirstAppCheckRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-guard-migration-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredContexts: ["build"], requiredAppChecks: [.init(name: "build", appID: 123)])
        var initial: AutomationIngressController? = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { _ in true }
        let saved = try #require(try await initial?.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: config)))
        initial = nil
        var stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        var routes = try #require(stored["routes"] as? [[String: Any]])
        var ci = try #require(routes[0]["githubCI"] as? [String: Any])
        ci["requiredContexts"] = ["build"] // exact storage written by the initial app-check release
        routes[0]["githubCI"] = ci; stored["routes"] = routes
        try JSONSerialization.data(withJSONObject: stored, options: [.sortedKeys]).write(to: state, options: .atomic)
        let recorder = CIRequestRecorder(), events = CIEventRecorder(); stub(recorder: recorder)
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        let restoredRoutes = await restarted.routes()
        let restored = try #require(restoredRoutes.first)
        expectNoDifference(restored, saved)
        let upgraded = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let upgradedRoutes = try #require(upgraded["routes"] as? [[String: Any]])
        let upgradedCI = try #require(upgradedRoutes[0]["githubCI"] as? [String: Any])
        #expect((upgradedCI["requiredContexts"] as? [String])?.contains(GitHubCIConfiguration.appCheckCompatibilityGuard) == true)
        let response = await restarted.process(try request(route: restored))
        #expect(response.status == 202)
        let recorded = await events.events
        expectNoDifference(try fields(try #require(recorded.first))["event"] as? String, "ci-passed")
    }

    @Test func aLegacyRewriteThatDropsAppChecksCannotEmitAWeakenedCIEvent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-guard-downgrade-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredAppChecks: [.init(name: "build", appID: 123)])
        let initial = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(), now: { now }) { _ in true }
        let saved = try await initial.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: config))
        var stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        var routes = try #require(stored["routes"] as? [[String: Any]])
        var ci = try #require(routes[0]["githubCI"] as? [String: Any])
        ci.removeValue(forKey: "requiredAppChecks")
        routes[0]["githubCI"] = ci; stored["routes"] = routes
        try JSONSerialization.data(withJSONObject: stored).write(to: state, options: .atomic)
        let recorder = CIRequestRecorder(), events = CIEventRecorder(); stub(recorder: recorder)
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        let response = await restarted.process(try request(route: saved))
        #expect(response.status != 202)
        #expect(await recorder.requests.isEmpty)
        #expect(await events.events.isEmpty)
    }

    @Test(arguments: ["pass", "wrong-app", "missing-app", "app-status-forgery", "failed-check"])
    func appChecksRequireExactRunNameAndAppIdentity(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredAppChecks: [.init(name: "build", appID: 123)])
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        let expected = mode == "pass" ? "ci-passed" : mode == "failed-check" ? "ci-failed" : "unknown"
        expectNoDifference(try fields(result.event)["event"] as? String, expected)
        #expect(result.pending == (expected == "unknown"))
    }

    @Test func changedAppBetweenSnapshotsFailsClosed() async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "app-change")
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredAppChecks: [.init(name: "build", appID: 123)])
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        await #expect(throws: GitHubCIVerificationError.response) {
            try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        }
    }

    @Test func missingAppCheckIsRetriedAndSurvivesRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-app-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "app-late")
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        var first: AutomationIngressController? = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        try await first?.start()
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read",
            requiredAppChecks: [.init(name: "build", appID: 123)])
        let route = try #require(try await first?.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: config)))
        await first?.setCIFollowUpDelayForTesting(.seconds(60))
        let response = try #require(await first?.process(request(route: route)))
        #expect(response.status == 202)
        let initialEvents = await events.events
        expectNoDifference(try fields(try #require(initialEvents.first))["event"] as? String, "unknown")
        first = nil
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        #expect(await restarted.routes().first?.githubCI?.appChecks == config.appChecks)
        await restarted.setCIFollowUpDelayForTesting(.milliseconds(10))
        try await restarted.restoreIfNeeded(localNetworkOptIn: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await events.events.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let received = await events.events
        #expect(received.count == 2)
        expectNoDifference(try fields(try #require(received.last))["event"] as? String, "ci-passed")
        try await restarted.stop()
    }

    @Test(arguments: [("build", "failed-check", false), ("build", "same-named-status-failure", false),
                      ("missing", "failed-check", true), ("missing", "empty", true)])
    func missingNamedChecksNeverEmitEvenWhenReportedChecksFailOrAreAbsent(scenario: (String, String, Bool)) async throws {
        let (name, mode, pending) = scenario
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read", requiredContexts: [name])
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        let result = try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        expectNoDifference(result.pending, pending)
        expectNoDifference(try fields(result.event)["event"] as? String, pending ? "unknown" : "ci-failed")
    }

    @Test func renamedRequiredCheckBetweenSnapshotsFailsClosed() async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "required-name-change")
        defer { CIURLProtocol.respond = nil }
        let config = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read", requiredContexts: ["build"])
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: config)
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "fixture", now: now)
        await #expect(throws: GitHubCIVerificationError.response) {
            try await GitHubCIVerifier(session: session()).verification(event: event, request: request, configuration: config, token: "ci-read-fixture")
        }
    }

    @Test func missingNamedCheckCanAppearDuringTheBackgroundRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-required-late-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "required-late")
        let configuration = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci", tokenReference: "read", requiredContexts: ["build"])
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"), auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration))
        let response = await host.process(try request(route: route)); expectNoDifference(response.status, 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await events.events.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let received = await events.events
        #expect(received.count == 2)
        expectNoDifference(try fields(try #require(received.first))["event"] as? String, "unknown")
        expectNoDifference(try fields(try #require(received.last))["event"] as? String, "ci-passed")
        try await host.stop()
    }

    @Test(arguments: ["", "owner", "owner/repo/extra", "../repo", "owner/%repo", "owner/repo?x"])
    func invalidRepositoryCannotDirectCredentialReads(repository: String) {
        #expect(throws: GitHubCIVerificationError.configuration) {
            try GitHubCIConfiguration(repository: repository, branch: "main", tokenReference: "read")
        }
    }
    @Test(arguments: ["", "@", "main..next", "/main", "main/", "main.lock", ".main", "main?x", "main%2fother", "ma\nin"])
    func invalidBranchCannotAlterAPIPath(branch: String) {
        #expect(throws: GitHubCIVerificationError.configuration) {
            try GitHubCIConfiguration(repository: "owner/repo", branch: branch, tokenReference: "read")
        }
    }
    @Test func optInRouteRoundTripsAndLegacyRoutesRemainUnconfigured() throws {
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing", githubCI: try configuration())
        let data = try JSONEncoder().encode(route)
        expectNoDifference(try JSONDecoder().decode(AutomationIngressRoute.self, from: data), route)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]); legacy.removeValue(forKey: "githubCI")
        #expect(try JSONDecoder().decode(AutomationIngressRoute.self, from: JSONSerialization.data(withJSONObject: legacy)).githubCI == nil)
        #expect(!String(decoding: data, as: UTF8.self).contains("ci-read-fixture"))
    }
    @Test(arguments: ["pass", "with-status", "neutral", "failed-check", "failed-status", "startup-failure", "pending-suite", "pending-check", "pending-status", "failed-pending", "empty", "old-head"])
    func readsAllReportedChecksAndWaitsForEveryPendingSource(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing")
        let request = try request(route: route)
        let original = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "nonce", now: now)
        let verified = try await GitHubCIVerifier(session: session()).verify(event: original, request: request,
            configuration: configuration(), token: "ci-read-fixture")
        let expected = ["pass", "with-status", "neutral"].contains(mode) ? "ci-passed"
            : ["failed-check", "failed-status", "startup-failure"].contains(mode) ? "ci-failed" : "unknown"
        expectNoDifference(try fields(verified)["event"] as? String, expected)
        #expect(verified.externalEventID.hasPrefix("github-ci:") == (expected != "unknown"))
        let requests = await recorder.requests
        expectNoDifference(requests.count, mode == "old-head" ? 1 : mode.hasPrefix("pending-") || mode == "failed-pending" ? 4 : 8)
    }
    @Test(arguments: ["workflow_run", "check_suite", "check_run", "status"])
    func terminalWebhookKindsUseTheSameLogicalReceipt(kind: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder)
        defer { CIURLProtocol.respond = nil }
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing")
        var receipts: [String] = []
        for (kind, id) in [(kind, "first"), ("workflow_run", "second")] {
            let request = try request(route: route, kind: kind, id: id)
            let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "nonce", now: now)
            let result = try await GitHubCIVerifier(session: session()).verify(event: event, request: request,
                configuration: configuration(), token: "ci-read-fixture")
            expectNoDifference(try fields(result)["event"] as? String, "ci-passed")
            receipts.append(result.externalEventID)
        }
        expectNoDifference(receipts[0], receipts[1])
    }
    @Test(arguments: ["wrong-repo", "fork", "wrong-branch", "pull-request", "bad-sha", "not-terminal"])
    func unqualifiedWebhookNeverFallsBackOrUsesTheToken(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder)
        defer { CIURLProtocol.respond = nil }
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing")
        let request = try request(route: route) { body in
            if mode == "wrong-repo" { body["repository"] = ["full_name": "private/other"] }
            var workflow = body["workflow_run"] as? [String: Any] ?? [:]
            if mode == "fork" { workflow["head_repository"] = ["full_name": "fork/project"] }
            if mode == "wrong-branch" { workflow["head_branch"] = "other" }
            if mode == "pull-request" { workflow["event"] = "pull_request" }
            if mode == "bad-sha" { workflow["head_sha"] = "main?token" }
            if mode == "not-terminal" { workflow["status"] = "in_progress" }
            body["workflow_run"] = workflow
        }
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "nonce", now: now)
        let result = try await GitHubCIVerifier(session: session()).verify(event: event, request: request,
            configuration: configuration(), token: "ci-read-fixture")
        expectNoDifference(try fields(result)["event"] as? String, "unknown")
        let requests = await recorder.requests; #expect(requests.isEmpty)
    }
    @Test(arguments: ["http-error", "redirect", "next-page", "oversized", "truncated", "overflow", "suite-count", "bad-sha", "unknown", "duplicate-status", "changed", "head-changed"])
    func incompleteChangingOrUntrustedReadsFailClosed(mode: String) async throws {
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        defer { CIURLProtocol.respond = nil }
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing")
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "nonce", now: now)
        await #expect(throws: GitHubCIVerificationError.response) {
            try await GitHubCIVerifier(session: session()).verify(event: event, request: request,
                configuration: configuration(), token: "ci-read-fixture")
        }
    }

    @Test(arguments: ["checks", "suites", "statuses", "maximum", "canonical-link", "pending", "pending-status", "failed", "changed-total", "changed-summary", "bad-link", "missing-link", "duplicate", "truncated", "changed-snapshot", "over-limit"])
    func paginatedReportedChecksRemainCompleteAndStable(mode: String) async throws {
        let recorder = CIRequestRecorder(), sha = sha
        CIURLProtocol.respond = { request in
            _ = await recorder.record(request)
            let url = try #require(request.url), path = url.path
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let page = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init) ?? 1
            let requests = await recorder.requests
            let checksSeen = requests.filter { $0.url?.path.hasSuffix("/check-runs") == true }.count
            var object: [String: Any], count = 1, key = ""
            if path.contains("/git/ref/") {
                object = ["ref": "refs/heads/feature/ci", "object": ["type": "commit", "sha": sha]]
            } else if path.hasSuffix("/check-suites") {
                key = "check_suites"
                count = mode == "suites" ? 101 : 1
                let suiteIDs = count == 1 ? [1] : Array(1...101)
                let suites: [[String: Any]] = suiteIDs.map { id in
                    ["id": id, "head_sha": sha, "status": "completed", "conclusion": "success",
                     "latest_check_runs_count": count == 1 && !["statuses", "pending-status", "changed-summary"].contains(mode) ? (mode == "maximum" ? 500 : 101) : 1]
                }
                object = [key: Array(suites.dropFirst((page - 1) * 100).prefix(100))]
            } else if path.hasSuffix("/check-runs") {
                key = "check_runs"
                count = ["statuses", "pending-status", "changed-summary"].contains(mode) ? 1 : mode == "over-limit" ? 501 : mode == "maximum" ? 500 : 101
                let runs: [[String: Any]] = (1...count).map { id in
                    let pending = mode == "pending" && id == 101
                    let failed = mode == "failed" && id == 101
                    let runID = mode == "changed-snapshot" && checksSeen > 2 && id == 101 ? 1_001 : mode == "duplicate" && id == 101 ? 100 : id
                    return ["id": runID, "head_sha": sha, "check_suite": ["id": mode == "suites" ? id : 1],
                            "status": pending ? "queued" : "completed", "conclusion": failed ? "failure" : "success"]
                }
                var pageRuns = Array(runs.dropFirst((page - 1) * 100).prefix(100))
                if mode == "truncated", page == 2 { pageRuns.removeAll() }
                object = [key: pageRuns]
                if mode == "changed-total", page == 2 { count = 102 }
            } else {
                key = "statuses"
                count = ["statuses", "pending-status", "changed-summary"].contains(mode) ? 101 : 0
                let statuses: [[String: Any]] = (0..<count).map { ["id": $0 + 1, "context": "ci-\($0)", "state": mode == "pending-status" && $0 == 100 ? "pending" : "success"] }
                object = ["sha": sha, "repository": ["full_name": "example/project"],
                          "state": count == 0 || mode == "pending-status" || mode == "changed-summary" && page == 2 ? "pending" : "success",
                          key: Array(statuses.dropFirst((page - 1) * 100).prefix(100))]
            }
            if !key.isEmpty { object["total_count"] = count }
            let pages = max(1, (count + 99) / 100)
            var links: [String] = []
            func link(_ number: Int, _ relation: String) -> String {
                var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                if mode == "canonical-link" {
                    components.path = "/repositories/123456/" + path.replacingOccurrences(of: "/repos/example/project/", with: "")
                }
                var next = (components.queryItems ?? []).filter { $0.name != "page" }
                next.append(URLQueryItem(name: "page", value: String(number)))
                components.queryItems = next
                return "<\(components.url!.absoluteString)>; rel=\"\(relation)\""
            }
            if page > 1 { links.append(link(page - 1, "prev")); links.append(link(1, "first")) }
            if page < pages { links.append(link(page + 1, "next")); links.append(link(pages, "last")) }
            if mode == "bad-link", path.hasSuffix("/check-runs") { links = ["<https://evil.invalid/steal>; rel=\"next\""] }
            if mode == "missing-link", path.hasSuffix("/check-runs"), page == 1 { links = [] }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: links.isEmpty ? [:] : ["Link": links.joined(separator: ", ")]))
            return (response, try JSONSerialization.data(withJSONObject: object))
        }
        defer { CIURLProtocol.respond = nil }
        let route = AutomationIngressRoute(name: "CI", provider: .github, secretReference: "signing")
        let request = try request(route: route)
        let event = try AutomationIngressEventNormalizer.event(route: route, request: request, nonce: "nonce", now: now)
        if ["changed-total", "changed-summary", "bad-link", "missing-link", "duplicate", "truncated", "changed-snapshot", "over-limit"].contains(mode) {
            await #expect(throws: GitHubCIVerificationError.response) {
                try await GitHubCIVerifier(session: session()).verify(event: event, request: request,
                    configuration: configuration(), token: "ci-read-fixture")
            }
        } else {
            let result = try await GitHubCIVerifier(session: session()).verify(event: event, request: request,
                configuration: configuration(), token: "ci-read-fixture")
            let expected = ["pending", "pending-status"].contains(mode) ? "unknown" : mode == "failed" ? "ci-failed" : "ci-passed"
            expectNoDifference(try fields(result)["event"] as? String, expected)
            if mode == "checks" {
                let root = FileManager.default.temporaryDirectory.appending(path: "paginated-ci-\(UUID())")
                defer { try? FileManager.default.removeItem(at: root) }
                let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
                let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
                    trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
                let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
                    auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
                    githubCI: .init(session: session())) { event in
                        _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
                    }
                let saved = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
                let accepted = await host.process(try self.request(route: saved, id: "first"))
                let duplicate = await host.process(try self.request(route: saved, kind: "status", id: "second"))
                expectNoDifference(accepted.status, 202); expectNoDifference(duplicate.status, 202)
                let history = await service.history(automationID: routine.id)
                expectNoDifference(history.count, 1)
            }
        }
    }

    @Test func signedIngressWaitsThenFiresOnceAcrossKindsAndReopenAndRetriesFailedReads() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(), secrets = CISecrets(), apiSession = session()
        func controller(service: AutomationService) throws -> AutomationIngressController {
            try .init(stateURL: root.appending(path: "routes.json"), auditURL: root.appending(path: "audit.json"),
                secrets: secrets, now: { now }, githubCI: .init(session: apiSession)) { event in
                    _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
                }
        }
        let host = try controller(service: service)
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        stub(recorder: recorder, mode: "pending-check")
        let pending = await host.process(try request(route: route, id: "pending")); expectNoDifference(pending.status, 202)
        let before = await service.history(automationID: routine.id); #expect(before.isEmpty)
        stub(recorder: recorder, mode: "http-error")
        let failed = await host.process(try request(route: route, id: "retry")); expectNoDifference(failed.status, 500)
        stub(recorder: recorder)
        let accepted = await host.process(try request(route: route, id: "retry")); expectNoDifference(accepted.status, 202)
        let firstHistory = await service.history(automationID: routine.id); expectNoDifference(firstHistory.count, 1)
        let reopenedService = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let reopenedHost = try controller(service: reopenedService)
        let replay = await reopenedHost.process(try request(route: route, kind: "status", id: "different-delivery"))
        expectNoDifference(replay.status, 202)
        let historyEncoder = JSONEncoder(); historyEncoder.dateEncodingStrategy = .millisecondsSince1970
        let historyDecoder = JSONDecoder(); historyDecoder.dateDecodingStrategy = .millisecondsSince1970
        let durableHistory = try historyDecoder.decode([AutomationRun].self, from: historyEncoder.encode(firstHistory))
        let finalHistory = await reopenedService.history(automationID: routine.id); expectNoDifference(finalHistory, durableHistory)
        stub(recorder: recorder, mode: "rerun")
        let rerun = await reopenedHost.process(try request(route: route, id: "rerun")); expectNoDifference(rerun.status, 202)
        let rerunHistory = await reopenedService.history(automationID: routine.id)
        expectNoDifference(rerunHistory.count, 2)
        expectNoDifference(rerunHistory.first { $0.id == durableHistory.first?.id }, durableHistory.first)
        let audits = await reopenedHost.audits()
        #expect(audits.contains { $0.reason == GitHubCIVerificationError.response.rawValue })
        for file in ["routes.json", "audit.json", "automations.json"] {
            #expect(!String(decoding: try Data(contentsOf: root.appending(path: file)), as: UTF8.self).contains("ci-read-fixture"))
        }
    }

    @Test func brieflyPendingChecksAreRecheckedOnceBeforeAcceptingTheDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-short-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-once")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
            }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let response = await host.process(try request(route: route)); expectNoDifference(response.status, 202)
        let history = await service.history(automationID: routine.id)
        expectNoDifference(history.count, 1)
        let requests = await recorder.requests
        expectNoDifference(requests.count, 12)
    }

    @Test(arguments: ["pending-twice", "pending-followup-error-once"])
    func pendingChecksCanFinishWithoutAnotherWebhookAndDoNotRunTwice(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let accepted = await host.process(try request(route: route)); expectNoDifference(accepted.status, 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await service.history(automationID: routine.id).isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await service.history(automationID: routine.id).count == 1)
        while !(await host.audits()).contains(where: { $0.reason == "queued CI follow-up" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let later = await host.process(try request(route: route, kind: "status", id: "later-delivery")); expectNoDifference(later.status, 202)
        #expect(await service.history(automationID: routine.id).count == 1)
        #expect(await host.audits().contains { $0.reason == "queued CI follow-up" })
        for file in ["routes.json", "audit.json", "automations.json"] {
            #expect(!String(decoding: try Data(contentsOf: root.appending(path: file)), as: UTF8.self).contains("ci-read-fixture"))
        }
    }

    @Test func verifiedFollowUpWaitsForExecutionContextAndRetriesWithinBudget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-preflight-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(), preflight = CIFollowUpPreflight(failures: 2)
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpPreflight: { await preflight.check() }) { event in
                _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await service.history(automationID: routine.id).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        while !(await host.audits()).contains(where: { $0.reason == "queued CI follow-up" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await preflight.calls == 3)
        #expect(await service.history(automationID: routine.id).count == 1)
        #expect((await host.audits()).contains { $0.reason == "queued CI follow-up" })
    }

    @Test func actualTriggerHubResumesFollowUpAfterContextRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-hub-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(), executor = CIContextControlledExecutor()
        stub(recorder: recorder, mode: "pending-twice")
        let hub = AutomationTriggerHub(service: service, executor: executor, debounce: .milliseconds(10))
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), preflight: { await hub.canAdmit($0) },
            followUpPreflight: { await hub.canStartBackgroundEvent() }) { event in await hub.ingest(event) }
        await host.setCIFollowUpDelayForTesting(.milliseconds(100))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        try await Task.sleep(for: .milliseconds(250))
        #expect(await recorder.requests.count == 8)
        #expect(await service.history(automationID: routine.id).isEmpty)
        await executor.setAvailable(true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await service.history(automationID: routine.id).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await service.history(automationID: routine.id).count == 1)
        await hub.waitUntilIdle()
    }

    @Test(arguments: [false, true])
    func queuedVerifiedFollowUpSurvivesRestartWithoutReplayingStaleHead(headChanges: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-queued-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), store = root.appending(path: "automations.json")
        let service = try AutomationService(storeURL: store)
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-twice")
        let hub = AutomationTriggerHub(service: service, executor: CIExecutor(), debounce: .seconds(3_600))
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { await hub.ciFollowUpDeliveryState(routeID: $0, eventID: $1) }) { await hub.ingest($0) }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route) { $0["private_marker"] = "PRIVATE_WEBHOOK_FIXTURE" }).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await host.audits()).contains(where: { $0.reason == "queued CI follow-up" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect((await host.audits()).contains { $0.reason == "queued CI follow-up" })
        try await Task.sleep(for: .milliseconds(80))
        let savedBytes = try Data(contentsOf: state)
        let saved = try #require(JSONSerialization.jsonObject(with: savedBytes) as? [String: Any])
        let pending = try #require(saved["ciFollowUps"] as? [[String: Any]])
        #expect(pending.count == 1 && pending.first?["attempts"] as? Int == 1)
        let eventID = try #require(pending.first?["eventID"] as? String)
        #expect(eventID.hasPrefix("github-ci:") && eventID.utf8.count == 74)
        #expect(!String(decoding: savedBytes, as: UTF8.self).contains("PRIVATE_WEBHOOK_FIXTURE"))
        #expect(!String(decoding: savedBytes, as: UTF8.self).contains("ci-read-fixture"))
        let requestCount = await recorder.requests.count
        try await Task.sleep(for: .milliseconds(80))
        #expect(await recorder.requests.count == requestCount)
        let restoredRoot = root.appending(path: "restored")
        try FileManager.default.createDirectory(at: restoredRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: state, to: restoredRoot.appending(path: "routes.json"))
        try FileManager.default.copyItem(at: store, to: restoredRoot.appending(path: "automations.json"))
        try await host.stop()
        await hub.cancel()
        if headChanges { stub(recorder: recorder, mode: "pending-followup-head") }
        let restoredService = try AutomationService(storeURL: restoredRoot.appending(path: "automations.json"))
        let restoredHub = AutomationTriggerHub(service: restoredService, executor: CIExecutor(), debounce: .milliseconds(10))
        let restored = try AutomationIngressController(stateURL: restoredRoot.appending(path: "routes.json"),
            auditURL: restoredRoot.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()),
            followUpDeliveryStatus: { await restoredHub.ciFollowUpDeliveryState(routeID: $0, eventID: $1) }) { await restoredHub.ingest($0) }
        await restored.setCIFollowUpDelayForTesting(.milliseconds(10))
        await restored.simulateListenerReadyForTesting()
        let restoredDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < restoredDeadline {
            let contents = try Data(contentsOf: restoredRoot.appending(path: "routes.json"))
            let object = try #require(JSONSerialization.jsonObject(with: contents) as? [String: Any])
            if (object["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await restoredHub.waitUntilIdle()
        #expect(await restoredService.history(automationID: routine.id).count == (headChanges ? 0 : 1))
        let final = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: restoredRoot.appending(path: "routes.json"))) as? [String: Any])
        #expect((final["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        try await restored.stop()
    }

    @Test(arguments: ["pass", "pending-once"])
    func immediatelyVerifiedCIIsRecoverableBeforeQueueConsumption(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-direct-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), store = root.appending(path: "automations.json")
        let service = try AutomationService(storeURL: store)
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        let hub = AutomationTriggerHub(service: service, executor: CIExecutor(), debounce: .seconds(3_600))
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { await hub.ciFollowUpDeliveryState(routeID: $0, eventID: $1) }) { await hub.ingest($0) }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route) { $0["private_marker"] = "PRIVATE_DIRECT_WEBHOOK" }).status == 202)
        let bytes = try Data(contentsOf: state)
        let saved = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let pending = try #require(saved["ciFollowUps"] as? [[String: Any]])
        #expect(pending.count == 1 && pending.first?["sha"] as? String == sha)
        let eventID = try #require(pending.first?["eventID"] as? String)
        #expect(eventID.hasPrefix("github-ci:") && eventID.utf8.count == 74)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("PRIVATE_DIRECT_WEBHOOK"))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("ci-read-fixture"))
        let restoredRoot = root.appending(path: "restored")
        try FileManager.default.createDirectory(at: restoredRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: state, to: restoredRoot.appending(path: "routes.json"))
        try FileManager.default.copyItem(at: store, to: restoredRoot.appending(path: "automations.json"))
        try await host.stop(); await hub.cancel()
        let restoredService = try AutomationService(storeURL: restoredRoot.appending(path: "automations.json"))
        let restoredHub = AutomationTriggerHub(service: restoredService, executor: CIExecutor(), debounce: .milliseconds(10))
        let restored = try AutomationIngressController(stateURL: restoredRoot.appending(path: "routes.json"),
            auditURL: restoredRoot.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()),
            followUpDeliveryStatus: { await restoredHub.ciFollowUpDeliveryState(routeID: $0, eventID: $1) }) { await restoredHub.ingest($0) }
        await restored.setCIFollowUpDelayForTesting(.milliseconds(10))
        await restored.simulateListenerReadyForTesting()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await restoredService.history(automationID: routine.id).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await restoredHub.waitUntilIdle()
        #expect(await restoredService.history(automationID: routine.id).count == 1)
        try await restored.stop()
    }

    @Test func immediatelyVerifiedCandidateIsSavedBeforeHandoffAndReleasedOnRejection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-direct-admission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), gate = CIGate(), events = CIEventRecorder()
        let recorder = CIRequestRecorder(); stub(recorder: recorder)
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { _, _ in .retained }) { event in
                await events.append(event)
                if await events.events.count == 1 { await gate.wait(); return false }
                return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let signed = try request(route: route, id: "direct-held") { $0["private_marker"] = "PRIVATE_DIRECT_HELD" }
        let first = Task { await host.process(signed) }
        defer { first.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        let bytes = try Data(contentsOf: state)
        let saved = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let pending = try #require(saved["ciFollowUps"] as? [[String: Any]])
        #expect(pending.count == 1 && (pending.first?["eventID"] as? String)?.hasPrefix("github-ci:") == true)
        #expect((saved["usedNonces"] as? [String: Any])?.count == 2)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("PRIVATE_DIRECT_HELD"))
        await host.simulateListenerReadyForTesting()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await recorder.requests.count == 13)
        await gate.release()
        #expect(await first.value.status == 503)
        let rejected = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((rejected["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        #expect((rejected["usedNonces"] as? [String: Any] ?? [:]).isEmpty)
        #expect(await host.process(signed).status == 202)
        #expect(await events.events.count == 2)
        try await host.stop()
    }

    @Test(arguments: ["old-head", "pending-check", "rerun", "failed-status", "http-error"])
    func immediatelyVerifiedCIRechecksSnapshotAfterSlowPreflight(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-snapshot-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), gate = CIGate(), events = CIEventRecorder()
        let recorder = CIRequestRecorder(); stub(recorder: recorder)
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            preflight: { _ in if !(await gate.entered) { await gate.wait() }; return true },
            followUpDeliveryStatus: { _, _ in .retained }) { event in await events.append(event); return true }
        await host.setCIFollowUpDelayForTesting(.seconds(3_600))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let signed = try request(route: route, id: "snapshot-retry")
        let first = Task { await host.process(signed) }
        defer { first.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        stub(recorder: recorder, mode: mode)
        await gate.release()
        let response = await first.value
        #expect(response.status == (mode == "http-error" ? 500 : 503))
        #expect(!String(decoding: response.body, as: UTF8.self).contains("ci-read-fixture"))
        #expect(await events.events.isEmpty)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((saved["usedNonces"] as? [String: Any] ?? [:]).isEmpty)
        #expect((saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        stub(recorder: recorder)
        #expect(await host.process(signed).status == 202)
        #expect(await events.events.count == 1)
        try await host.stop()
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func revocationDuringCIConfirmationPreventsHandoff(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-confirm-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, gate: gate, gateIndex: 9)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpDeliveryStatus: { _, _ in .retained }) { event in
                await events.append(event); return true
            }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let first = Task { await host.process(try request(route: route)) }
        defer { first.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        await gate.release()
        #expect(try await first.value.status == 404)
        #expect(await events.events.isEmpty)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "routes.json"))) as? [String: Any])
        #expect((saved["usedNonces"] as? [String: Any] ?? [:]).isEmpty)
    }

    @Test func ciSignatureFreshnessIsRecheckedAfterConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-confirm-freshness-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder(), events = CIEventRecorder(), clock = CIFollowUpClock()
        stub(recorder: recorder, gate: gate, gateIndex: 9)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { clock.now() },
            githubCI: .init(session: session()), followUpDeliveryStatus: { _, _ in .retained }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.seconds(3_600))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let signed = try request(route: route)
        var headers = signed.headers; headers["x-filicon-timestamp"] = "3000"
        let timed = AutomationHTTPRequest(method: signed.method, path: signed.path, headers: headers, body: signed.body)
        let first = Task { await host.process(timed) }
        defer { first.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        clock.advance(301)
        await gate.release()
        #expect(await first.value.status == 401)
        #expect(await events.events.isEmpty)
        headers["x-filicon-timestamp"] = "3301"
        let refreshed = AutomationHTTPRequest(method: signed.method, path: signed.path, headers: headers, body: signed.body)
        #expect(await host.process(refreshed).status == 202)
        #expect(await events.events.count == 1)
        try await host.stop()
    }

    @Test func ciExpiredDuringPreflightDoesNotPerformConfirmationRead() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-freshness-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder(), events = CIEventRecorder(), clock = CIFollowUpClock()
        stub(recorder: recorder)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { clock.now() },
            githubCI: .init(session: session()),
            preflight: { _ in if !(await gate.entered) { await gate.wait() }; return true },
            followUpDeliveryStatus: { _, _ in .retained }) { event in await events.append(event); return true }
        await host.setCIFollowUpDelayForTesting(.seconds(3_600))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let signed = try request(route: route)
        var headers = signed.headers; headers["x-filicon-timestamp"] = "3000"
        let timed = AutomationHTTPRequest(method: signed.method, path: signed.path, headers: headers, body: signed.body)
        let first = Task { await host.process(timed) }
        defer { first.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        #expect(await recorder.requests.count == 8)
        clock.advance(301)
        await gate.release()
        #expect(await first.value.status == 401)
        #expect(await recorder.requests.count == 8)
        #expect(await events.events.isEmpty)
        headers["x-filicon-timestamp"] = "3301"
        let refreshed = AutomationHTTPRequest(method: signed.method, path: signed.path, headers: headers, body: signed.body)
        #expect(await host.process(refreshed).status == 202)
        #expect(await events.events.count == 1)
        try await host.stop()
    }

    @Test(arguments: ["pass", "pending-check"])
    func anotherCIResultForUnresolvedHeadCanRetryWithoutOverwriting(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-direct-conflict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), recorder = CIRequestRecorder()
        stub(recorder: recorder, mode: mode)
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { _, _ in .retained }) { _ in true }
        await host.setCIFollowUpDelayForTesting(.seconds(3_600))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route, id: "first")).status == 202)
        let before = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let original = try #require((before["ciFollowUps"] as? [[String: Any]])?.first)
        stub(recorder: recorder, mode: "rerun")
        let next = try request(route: route, id: "second")
        #expect(await host.process(next).status == 503)
        let blocked = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let retained = try #require((blocked["ciFollowUps"] as? [[String: Any]])?.first)
        #expect((retained["eventID"] as? String) == (original["eventID"] as? String))
        #expect(!(blocked["usedNonces"] as? [String: Any] ?? [:]).keys.contains { $0.contains("second") })
        try await host.removeRoute(id: route.id)
        _ = try await host.saveRoute(route)
        #expect(await host.process(next).status == 202)
        try await host.stop()
    }

    @Test func anotherVerifiedResultCanRetryAfterPriorClaimIsAcknowledged() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-direct-serial-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), recorder = CIRequestRecorder(), status = CIDeliveryStateSwitch()
        stub(recorder: recorder)
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { _, _ in await status.value() }) { _ in true }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route, id: "first")).status == 202)
        let before = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let firstID = try #require((before["ciFollowUps"] as? [[String: Any]])?.first?["eventID"] as? String)
        stub(recorder: recorder, mode: "rerun")
        let next = try request(route: route, id: "second")
        #expect(await host.process(next).status == 503)
        await status.acknowledge()
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while ContinuousClock.now < deadline {
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            if (saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await host.process(next).status == 202)
        let after = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        let secondID = try #require((after["ciFollowUps"] as? [[String: Any]])?.first?["eventID"] as? String)
        #expect(secondID != firstID)
        try await host.stop()
    }

    @Test func immediatelyVerifiedCIDoesNotConsumeNonceWhenRecoveryCapacityIsFull() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-direct-capacity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), recorder = CIRequestRecorder()
        stub(recorder: recorder, mode: "pending-check")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), limits: .init(maximumConcurrentRequests: 32), now: { now },
            githubCI: .init(session: session()), followUpDeliveryStatus: { _, _ in .retained }) { _ in true }
        await host.setCIFollowUpDelayForTesting(.seconds(3_600))
        var routes: [AutomationIngressRoute] = []
        var deliveries: [AutomationHTTPRequest] = []
        for index in 0..<17 {
            let route = try await host.saveRoute(.init(name: "CI \(index)", provider: .github, secretReference: "signing", githubCI: configuration()))
            routes.append(route)
            if index < 16 { deliveries.append(try request(route: route, id: "pending-\(index)")) }
        }
        let statuses = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for delivery in deliveries { group.addTask { await host.process(delivery).status } }
            var values: [Int] = []
            for await status in group { values.append(status) }
            return values
        }
        #expect(statuses.count == 16 && statuses.allSatisfy { $0 == 202 })
        stub(recorder: recorder)
        let overflow = try request(route: routes[16], id: "overflow")
        #expect(await host.process(overflow).status == 503)
        let full = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((full["ciFollowUps"] as? [[String: Any]])?.count == 16)
        #expect(!(full["usedNonces"] as? [String: Any] ?? [:]).keys.contains { $0.contains("overflow") })
        try await host.removeRoute(id: routes[0].id)
        #expect(await host.process(overflow).status == 202)
        try await host.stop()
    }

    @Test func revokingRouteWhileDeliveryStatusIsPendingCannotRedeliver() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-receipt-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpDeliveryStatus: { _, _ in
                await gate.wait(); return .missing
            }) { event in await events.append(event); return true }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        #expect(await events.events.count == 2)
        try await host.removeRoute(id: route.id)
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await events.events.count == 2)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "routes.json"))) as? [String: Any])
        #expect((saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
    }

    @Test func durableClaimIsAcknowledgedEvenIfStatusReturnsAfterDeadline() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-receipt-age-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder(), clock = CIFollowUpClock()
        stub(recorder: recorder, mode: "pending-twice")
        let state = root.appending(path: "routes.json")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { clock.now() }, githubCI: .init(session: session()),
            followUpDeliveryStatus: { _, _ in await gate.wait(); return .consumed }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        clock.advance(601)
        await gate.release()
        while ContinuousClock.now < deadline {
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            if (saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        #expect(!(await host.audits()).contains { $0.reason == "CI follow-up expired before a verified result was delivered" })
        #expect(await events.events.count == 2)
    }

    @Test func failedReceiptWriteDoesNotHandOffAndCanRecover() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-receipt-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let state = root.appending(path: "routes.json"), backup = root.appending(path: "routes.backup")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session()),
            followUpPreflight: { if !(await gate.entered) { await gate.wait() }; return true },
            followUpDeliveryStatus: { _, eventID in
                let delivered = await events.events.contains { $0.externalEventID == eventID }
                return delivered ? .consumed : .missing
            }) { event in await events.append(event); return true }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        try FileManager.default.moveItem(at: state, to: backup)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        await gate.release()
        while await recorder.requests.count < 16, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await events.events.count == 1)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.moveItem(at: backup, to: state)
        await host.simulateListenerReadyForTesting()
        while await events.events.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await events.events.count == 2)
        while ContinuousClock.now < deadline {
            let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
            if (saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((saved["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        try await host.stop()
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func revocationDuringFollowUpPreflightPreventsLateDelivery(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpPreflight: { await gate.wait(); return true }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route) { $0["private_marker"] = "PRIVATE_PREFLIGHT_FIXTURE" }).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        let storedBytes = try Data(contentsOf: root.appending(path: "routes.json"))
        let stored = try #require(JSONSerialization.jsonObject(with: storedBytes) as? [String: Any])
        #expect((stored["ciFollowUps"] as? [[String: Any]])?.count == 1)
        #expect(!String(decoding: storedBytes, as: UTF8.self).contains("PRIVATE_PREFLIGHT_FIXTURE"))
        #expect(!String(decoding: storedBytes, as: UTF8.self).contains("ci-read-fixture"))
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await events.events.count == 1)
        #expect(!(await host.audits()).contains { $0.reason == "queued CI follow-up" })
    }

    @Test func unavailableFollowUpContextStopsAfterTheExistingAttemptLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-limit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), preflight = CIFollowUpPreflight(failures: 100), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpPreflight: { await preflight.check() }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await host.audits()).contains(where: { $0.reason == "CI follow-up expired before a verified result was delivered" }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await preflight.calls == 6)
        #expect(await events.events.count == 1)
        #expect((await host.audits()).contains { $0.reason == "CI follow-up expired before a verified result was delivered" })
        let stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "routes.json"))) as? [String: Any])
        #expect((stored["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
    }

    @Test func followUpExpiringDuringPreflightDoesNotDeliverLateResult() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-age-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder(), clock = CIFollowUpClock()
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { clock.now() },
            githubCI: .init(session: session()), followUpPreflight: { await gate.wait(); return true }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        clock.advance(601)
        await gate.release()
        while !(await host.audits()).contains(where: { $0.reason == "CI follow-up expired before a verified result was delivered" }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await events.events.count == 1)
        #expect((await host.audits()).contains { $0.reason == "CI follow-up expired before a verified result was delivered" })
    }

    @Test func followUpReadsBranchHeadAfterWaitingForContext() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-preflight-head-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), gate = CIGate(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-followup-head")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session()), followUpPreflight: { await gate.wait(); return true }) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        #expect(await host.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        #expect(await recorder.requests.count == 8)
        await gate.release()
        while await recorder.requests.count < 9, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await recorder.requests.count == 9)
        #expect(await events.events.count == 1)
        #expect(!(await host.audits()).contains { $0.reason == "queued CI follow-up" })
    }

    @Test(arguments: [false, true])
    func pendingFollowUpRestoresAfterRestartWithoutRetainingWebhookBody(expired: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-twice")
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        var first: AutomationIngressController? = try AutomationIngressController(stateURL: state,
            auditURL: audit, secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in
                await events.append(event); return true
            }
        try await first?.start()
        let requiredConfiguration = try GitHubCIConfiguration(repository: "example/project", branch: "feature/ci",
            tokenReference: "read", requiredContexts: ["build"])
        let route = try #require(try await first?.saveRoute(.init(name: "CI", provider: .github,
            secretReference: "signing", githubCI: requiredConfiguration)))
        await first?.setCIFollowUpDelayForTesting(.seconds(60))
        let response = try #require(await first?.process(request(route: route, id: "PRIVATE_DELIVERY_MARKER") { body in
            body["private_marker"] = "PRIVATE_WEBHOOK_MARKER"
        }))
        expectNoDifference(response.status, 202)
        let bytes = try Data(contentsOf: state)
        let stored = String(decoding: bytes, as: UTF8.self)
        #expect(!stored.contains("PRIVATE_WEBHOOK_MARKER"))
        #expect(!stored.contains("ci-read-fixture"))
        #expect(stored.contains(sha))
        first = nil
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { expired ? now.addingTimeInterval(601) : now }, githubCI: .init(session: session())) { event in
                await events.append(event); return true
            }
        #expect(await restarted.routes().first?.githubCI?.requiredCheckNames == ["build"])
        await restarted.setCIFollowUpDelayForTesting(.milliseconds(10))
        try await restarted.restoreIfNeeded(localNetworkOptIn: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        if expired {
            while await restarted.status().state != .running, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(100))
            #expect(await recorder.requests.count == 8)
            #expect(await events.events.count == 1)
            #expect(!String(decoding: try Data(contentsOf: state), as: UTF8.self).contains(sha))
        } else {
            while await events.events.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let resumed = try #require(await events.events.last)
            expectNoDifference(try fields(resumed)["event"] as? String, "ci-passed")
            expectNoDifference(try fields(resumed)["branch"] as? String, "feature/ci")
            #expect(!String(decoding: resumed.payloadJSON, as: UTF8.self).contains("PRIVATE_WEBHOOK_MARKER"))
            #expect(await events.events.count == 2)
        }
        try await restarted.stop()
    }

    @Test func verifiedPendingWorkIsDurableBeforeSinkAcknowledges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-handoff-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        let recorder = CIRequestRecorder(), events = CIEventRecorder(), gate = CIGate()
        stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { _ in await gate.wait(); return false }
        try await host.start()
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let delivery = Task { await host.process(try request(route: route, id: "held-delivery") { $0["private_marker"] = "PRIVATE_WEBHOOK" }) }
        defer { delivery.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        await host.simulateListenerReadyForTesting()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await recorder.requests.count == 8)
        let bytes = try Data(contentsOf: state)
        let stored = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let pending = try #require(stored["ciFollowUps"] as? [[String: Any]])
        #expect(pending.count == 1 && pending.first?["sha"] as? String == sha)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("PRIVATE_WEBHOOK"))
        let replay = try #require(stored["usedNonces"] as? [String: Any])
        #expect(replay.keys.contains { $0.contains("held-delivery") })
        let restoredRoot = root.appending(path: "restored")
        try FileManager.default.createDirectory(at: restoredRoot, withIntermediateDirectories: true)
        let restoredState = restoredRoot.appending(path: "routes.json")
        try bytes.write(to: restoredState)
        let restored = try AutomationIngressController(stateURL: restoredState, auditURL: restoredRoot.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in await events.append(event); return true }
        await restored.setCIFollowUpDelayForTesting(.milliseconds(10))
        try await restored.restoreIfNeeded(localNetworkOptIn: false)
        while await events.events.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let result = try #require(await events.events.first)
        expectNoDifference(try fields(result)["event"] as? String, "ci-passed")
        try await restored.stop()
        await gate.release()
        let deliveryResult = try await delivery.value
        expectNoDifference(deliveryResult.status, 503)
        let after = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((after["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        try await host.stop()
    }

    @Test func rejectedDeliveryDoesNotCancelAnotherAcceptedPendingDelivery() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-admission-sharing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder(), gate = CIGate()
        stub(recorder: recorder, mode: "pending-check")
        let state = root.appending(path: "routes.json")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in
                if event.externalEventID == "rejected" { await gate.wait(); return false }
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.seconds(2))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let rejected = Task { await host.process(try request(route: route, id: "rejected")) }
        defer { rejected.cancel(); Task { await gate.release(); try? await host.stop() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        let accepted = await host.process(try request(route: route, id: "accepted"))
        expectNoDifference(accepted.status, 202)
        await gate.release(); let rejectedResult = try await rejected.value
        expectNoDifference(rejectedResult.status, 503)
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((saved["ciFollowUps"] as? [[String: Any]])?.count == 1)
        stub(recorder: recorder)
        while !(await host.audits()).contains(where: { $0.reason == "queued CI follow-up" }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect((await host.audits()).contains { $0.reason == "queued CI follow-up" })
        let results = await events.events
        #expect(try results.contains { try fields($0)["event"] as? String == "ci-passed" })
        try await host.stop()
    }

    @Test func rejectedPendingDeliveryReleasesBothReplayKeysAndTheCandidateForRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-handoff-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-check")
        let state = root.appending(path: "routes.json")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in
                await events.append(event); return await events.events.count > 1
            }
        await host.setCIFollowUpDelayForTesting(.seconds(30))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let request = try request(route: route, id: "retry")
        let rejectedResponse = await host.process(request)
        expectNoDifference(rejectedResponse.status, 503)
        let rejected = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((rejected["usedNonces"] as? [String: Any] ?? [:]).isEmpty)
        #expect((rejected["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        let acceptedResponse = await host.process(request)
        expectNoDifference(acceptedResponse.status, 202)
        let accepted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((accepted["usedNonces"] as? [String: Any])?.count == 2)
        #expect((accepted["ciFollowUps"] as? [[String: Any]])?.count == 1)
        try await host.stop()
    }

    @Test func pendingAdmissionPersistenceFailureDoesNotReachTheSinkAndCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-handoff-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(), events = CIEventRecorder()
        stub(recorder: recorder, mode: "pending-check")
        let state = root.appending(path: "routes.json"), backup = root.appending(path: "routes.backup")
        let host = try AutomationIngressController(stateURL: state, auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { event in
                await events.append(event); return true
            }
        await host.setCIFollowUpDelayForTesting(.seconds(30))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let request = try request(route: route, id: "write-retry")
        try FileManager.default.moveItem(at: state, to: backup)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        let failedResponse = await host.process(request)
        expectNoDifference(failedResponse.status, 500)
        #expect(await events.events.isEmpty)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.moveItem(at: backup, to: state)
        let retryResponse = await host.process(request)
        expectNoDifference(retryResponse.status, 202)
        #expect(await events.events.count == 1)
        let persisted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any])
        #expect((persisted["usedNonces"] as? [String: Any])?.count == 2)
        #expect((persisted["ciFollowUps"] as? [[String: Any]])?.count == 1)
        try await host.stop()
    }

    @Test func followUpAttemptBudgetDoesNotResetAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-restart-budget-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-check")
        let state = root.appending(path: "routes.json"), audit = root.appending(path: "audit.json")
        var first: AutomationIngressController? = try AutomationIngressController(stateURL: state, auditURL: audit,
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { _ in true }
        try await first?.start()
        await first?.setCIFollowUpDelayForTesting(.seconds(1))
        let route = try #require(try await first?.saveRoute(.init(name: "CI", provider: .github,
            secretReference: "signing", githubCI: configuration())))
        #expect(await first?.process(try request(route: route)).status == 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await recorder.requests.count < 12, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await recorder.requests.count == 12)
        try await Task.sleep(for: .milliseconds(100))
        first = nil
        let restarted = try AutomationIngressController(stateURL: state, auditURL: audit, secrets: CISecrets(),
            now: { now }, githubCI: .init(session: session())) { _ in true }
        await restarted.setCIFollowUpDelayForTesting(.milliseconds(10))
        try await restarted.restoreIfNeeded(localNetworkOptIn: false)
        while !(await restarted.audits()).contains(where: { $0.reason == "CI follow-up expired before a verified result was delivered" }),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await recorder.requests.count == 32)
        #expect((await restarted.audits()).contains { $0.reason == "CI follow-up expired before a verified result was delivered" })
        try await restarted.stop()
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func pendingFollowUpStopsWhenItsRouteIsRevoked(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                #expect((try? fields(event)["event"] as? String) == "unknown"); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(100))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let accepted = await host.process(try request(route: route)); expectNoDifference(accepted.status, 202)
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        let state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "routes.json"))) as? [String: Any])
        #expect((state["ciFollowUps"] as? [[String: Any]] ?? []).isEmpty)
        try await Task.sleep(for: .milliseconds(180))
        #expect(await recorder.requests.count == 8)
    }

    @Test func pendingFollowUpHasAFixedAttemptLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-bound-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-check")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                #expect((try? fields(event)["event"] as? String) == "unknown"); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let accepted = await host.process(try request(route: route)); expectNoDifference(accepted.status, 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await recorder.requests.count < 32, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await recorder.requests.count == 32)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.requests.count == 32)
        #expect((await host.audits()).contains { $0.reason == "CI follow-up expired before a verified result was delivered" })
    }

    @Test func followUpDiscardsTheOldCommitWhenTheBranchHeadChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-head-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-followup-head")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                #expect((try? fields(event)["event"] as? String) == "unknown"); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let accepted = await host.process(try request(route: route)); expectNoDifference(accepted.status, 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await recorder.requests.count < 9, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.requests.count == 9)
        #expect(!(await host.audits()).contains { $0.reason == "queued CI follow-up" })
    }

    @Test func duplicatePendingNotificationsShareOneFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-dedup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-check")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { _ in true }
        await host.setCIFollowUpDelayForTesting(.seconds(2))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let first = try request(route: route, id: "first"), second = try request(route: route, id: "second")
        async let a = host.process(first); async let b = host.process(second)
        let results = await [a, b]
        #expect(results.allSatisfy { $0.status == 202 })
        #expect(await recorder.requests.count == 16)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await recorder.requests.count < 20, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await recorder.requests.count == 20)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.requests.count == 20)
        try await host.stop()
    }

    @Test func followUpCapacityIsBoundedAndRecorded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-capacity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-check")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(),
            limits: .init(maximumConcurrentRequests: 32), now: { now }, githubCI: .init(session: session())) { _ in true }
        await host.setCIFollowUpDelayForTesting(.seconds(10))
        var requests: [AutomationHTTPRequest] = []
        for index in 0..<17 {
            let route = try await host.saveRoute(.init(name: "CI \(index)", provider: .github, secretReference: "signing", githubCI: configuration()))
            requests.append(try request(route: route, id: "delivery-\(index)"))
        }
        let responses = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            for request in requests { group.addTask { await host.process(request).status } }
            var values: [Int] = []
            for await value in group { values.append(value) }
            return values
        }
        #expect(responses.count == 17 && responses.allSatisfy { $0 == 202 })
        #expect((await host.audits()).filter { $0.reason == "CI follow-up capacity reached" }.count == 1)
        try await host.stop()
    }

    @Test func routeChangeWhileTheInitialEventIsQueuedDoesNotScheduleAStaleFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-sink-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-twice")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { _ in await gate.wait(); return true }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let request = try request(route: route)
        let delivery = Task { await host.process(request) }
        defer { delivery.cancel(); Task { await gate.release() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        try await host.removeRoute(id: route.id)
        await gate.release()
        let result = await delivery.value; expectNoDifference(result.status, 202)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await recorder.requests.count == 8)
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func revocationDuringAFollowUpReadPreventsTheLateResult(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-followup-read-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder()
        stub(recorder: recorder, mode: "pending-twice", gate: gate, gateIndex: 9)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                #expect((try? fields(event)["event"] as? String) == "unknown"); return true
            }
        await host.setCIFollowUpDelayForTesting(.milliseconds(10))
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let accepted = await host.process(try request(route: route)); expectNoDifference(accepted.status, 202)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        if !(await gate.entered) { await gate.release() }
        try #require(await gate.entered)
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!(await host.audits()).contains { $0.reason == "queued CI follow-up" })
    }

    @Test(arguments: ["pending-check", "pending-head", "pending-error"])
    func pendingRecheckIsBoundedAndNeverEmitsAnUnverifiedResult(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-short-bound-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: mode)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                let kind = try? fields(event)["event"] as? String
                #expect(kind == "unknown" || mode == "pending-error" && kind == "ci-passed")
                return true
            }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let response = await host.process(try request(route: route))
        expectNoDifference(response.status, mode == "pending-error" ? 500 : 202)
        let requests = await recorder.requests
        expectNoDifference(requests.count, mode == "pending-check" ? 8 : 5)
        if mode == "pending-error" {
            stub(recorder: recorder)
            // A failed recheck does not consume the signed delivery's nonce.
            let retried = await host.process(try request(route: route))
            expectNoDifference(retried.status, 202)
        }
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func revocationWhileWaitingForPendingRecheckPreventsFurtherReads(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-short-revoked-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-check")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { _ in Issue.record("Revoked CI reached sink"); return true }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let pending = Task { await host.process(try request(route: route)) }
        defer { pending.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await recorder.requests.count < 4, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let count = await recorder.requests.count
        try #require(count == 4)
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        let result = try await pending.value
        expectNoDifference(result.status, 404)
        let requests = await recorder.requests
        expectNoDifference(requests.count, 4)
    }

    @Test func duplicateDeliveryDuringPendingWaitCannotTriggerTwice() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "verified-ci-short-replay-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: UUID(), name: "CI", prompt: "Review CI result",
            trigger: .platform(.github(try .init(repo: "example/project", events: ["ci-passed"], ciBranch: "feature/ci")))))
        let recorder = CIRequestRecorder(); stub(recorder: recorder, mode: "pending-once")
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"),
            auditURL: root.appending(path: "audit.json"), secrets: CISecrets(), now: { now },
            githubCI: .init(session: session())) { event in
                _ = await service.fire(events: [event], executor: CIExecutor(), now: now); return true
            }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let delivery = try request(route: route)
        let first = Task { await host.process(delivery) }
        defer { first.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await recorder.requests.count < 4, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let count = await recorder.requests.count
        try #require(count == 4)
        let duplicate = await host.process(delivery)
        expectNoDifference(duplicate.status, 202)
        let delayed = await first.value
        expectNoDifference(delayed.status, 401)
        let history = await service.history(automationID: routine.id)
        expectNoDifference(history.count, 1)
    }

    @Test(arguments: ["remove", "route-aba", "stop"])
    func revocationDuringTheReadCannotQueueAnEvent(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "revoked-ci-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let gate = CIGate(), recorder = CIRequestRecorder(); stub(recorder: recorder, gate: gate)
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"), auditURL: root.appending(path: "audit.json"),
            secrets: CISecrets(), now: { now }, githubCI: .init(session: session())) { _ in Issue.record("Revoked CI reached sink"); return true }
        let route = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let task = Task { await host.process(try request(route: route)) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        if !entered { await gate.release(); task.cancel() }
        try #require(entered)
        if mode == "remove" { try await host.removeRoute(id: route.id) }
        if mode == "route-aba" {
            var changed = route; changed.enabled = false; _ = try await host.saveRoute(changed); _ = try await host.saveRoute(route)
        }
        if mode == "stop" { try await host.stop() }
        await gate.release()
        let response = try await task.value
        expectNoDifference(response.status, 404)
    }

    @Test func badSignatureAndNonCIEventsNeverReadTheAPITokenAndLegacyCIRemainsSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ci-signature-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root); CIURLProtocol.respond = nil }
        let recorder = CIRequestRecorder(); stub(recorder: recorder)
        let secrets = CISecrets()
        let host = try AutomationIngressController(stateURL: root.appending(path: "routes.json"), auditURL: root.appending(path: "audit.json"),
            secrets: secrets, now: { now }, githubCI: .init(session: session())) { event in
                let payload = try? fields(event)
                #expect(["pr-opened", "ci-passed"].contains(payload?["event"] as? String ?? ""))
                #expect(payload?["ciVerification"] == nil)
                return true
            }
        let verified = try await host.saveRoute(.init(name: "CI", provider: .github, secretReference: "signing", githubCI: configuration()))
        let validRequest = try request(route: verified)
        var badHeaders = validRequest.headers; badHeaders["x-hub-signature-256"] = "sha256=bad"
        let rejected = await host.process(.init(method: "POST", path: verified.path, headers: badHeaders, body: validRequest.body))
        expectNoDifference(rejected.status, 401)
        let pr = await host.process(try request(route: verified, kind: "pull_request", id: "pr") { body in
            body["action"] = "opened"; body["pull_request"] = ["user": ["login": "author"]]
        })
        expectNoDifference(pr.status, 202)
        let legacy = try await host.saveRoute(.init(name: "Legacy CI", provider: .github, secretReference: "signing"))
        let legacyResult = await host.process(try request(route: legacy)); expectNoDifference(legacyResult.status, 202)
        let reads = await secrets.reads; expectNoDifference(reads, ["signing", "signing", "signing"])
        let requests = await recorder.requests; #expect(requests.isEmpty)
    }
}
