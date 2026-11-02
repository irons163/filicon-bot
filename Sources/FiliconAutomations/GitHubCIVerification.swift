import CryptoKit
import Foundation

/// A human-configured check-run name and its GitHub App numeric ID. Commit
/// statuses do not carry this check-run app identity and cannot satisfy it.
public struct GitHubRequiredAppCheck: Codable, Hashable, Sendable {
    public let name: String
    public let appID: Int
    public init(name: String, appID: Int) { self.name = name; self.appID = appID }

    public static func parse(_ input: String) throws -> [Self] {
        let lines = input.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count <= 50 else { throw GitHubCIVerificationError.requiredApps }
        let values = try lines.map { line -> Self in
            guard let colon = line.firstIndex(of: ":") else { throw GitHubCIVerificationError.requiredApps }
            let id = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let name = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }), id.first != "0",
                  let appID = Int(id), appID <= 9_007_199_254_740_991 else { throw GitHubCIVerificationError.requiredApps }
            return .init(name: name, appID: appID)
        }
        try validate(values)
        return values
    }

    fileprivate static func validate(_ checks: [Self]) throws {
        guard checks.count <= 50, Set(checks).count == checks.count,
              checks.allSatisfy({ $0.appID > 0 && $0.appID <= 9_007_199_254_740_991
                  && !$0.name.isEmpty && $0.name.utf8.count <= 200
                  && $0.name == $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
                  && $0.name.rangeOfCharacter(from: .controlCharacters) == nil }) else {
            throw GitHubCIVerificationError.requiredApps
        }
    }
}

public struct GitHubCIConfiguration: Codable, Hashable, Sendable {
    // Older versions that understand requiredContexts reject control
    // characters before querying GitHub, instead of ignoring app identity.
    static let appCheckCompatibilityGuard = "\u{0}filicon-github-app-check-v1"
    static let pullRequestCompatibilityGuard = "\u{0}filicon-github-pr-ci-v1"
    static let automaticChecksCompatibilityGuard = "\u{0}filicon-github-auto-checks-v1"
    public let repository: String
    public let branch: String
    public let tokenReference: String
    // Optional keeps routes saved before this feature readable.
    public let requiredContexts: [String]?
    public var requiredCheckNames: [String] { (requiredContexts ?? []).filter { $0 != Self.appCheckCompatibilityGuard && $0 != Self.pullRequestCompatibilityGuard && $0 != Self.automaticChecksCompatibilityGuard } }
    public let requiredAppChecks: [GitHubRequiredAppCheck]?
    public var appChecks: [GitHubRequiredAppCheck] { requiredAppChecks ?? [] }
    /// Nil monitors a branch head; a value monitors only this PR's head.
    public let pullRequestNumber: Int?
    /// Opt in to reading current branch protection and active rulesets.
    public let automaticRequiredChecks: Bool?

    public init(repository: String, branch: String, tokenReference: String, requiredContexts: [String] = [],
                requiredAppChecks: [GitHubRequiredAppCheck] = [], pullRequestNumber: Int? = nil,
                automaticRequiredChecks: Bool = false) throws {
        guard !requiredContexts.contains(Self.appCheckCompatibilityGuard), !requiredContexts.contains(Self.pullRequestCompatibilityGuard),
              !requiredContexts.contains(Self.automaticChecksCompatibilityGuard) else { throw GitHubCIVerificationError.requiredNames }
        self.repository = repository.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        self.tokenReference = tokenReference
        let guarded = requiredContexts + (requiredAppChecks.isEmpty ? [] : [Self.appCheckCompatibilityGuard])
            + (pullRequestNumber == nil ? [] : [Self.pullRequestCompatibilityGuard])
            + (automaticRequiredChecks ? [Self.automaticChecksCompatibilityGuard] : [])
        self.requiredContexts = guarded.isEmpty ? nil : guarded
        self.requiredAppChecks = requiredAppChecks.isEmpty ? nil : requiredAppChecks
        self.pullRequestNumber = pullRequestNumber
        self.automaticRequiredChecks = automaticRequiredChecks ? true : nil
        try validate()
    }

    public func validate() throws {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.count <= 100 && $0 != "." && $0 != ".."
            && $0.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil }),
              !branch.isEmpty, branch != "@", branch.utf8.count <= 200,
              !branch.hasPrefix("/"), !branch.hasSuffix("/"), !branch.hasSuffix("."),
              !branch.contains(".."), !branch.contains("//"), !branch.contains("@{"),
              !branch.split(separator: "/").contains(where: { $0.hasPrefix(".") || $0.hasSuffix(".lock") }),
              branch.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)
                .union(CharacterSet(charactersIn: "~^:?*[\\%#"))) == nil,
              !tokenReference.isEmpty, tokenReference.utf8.count <= 300 else { throw GitHubCIVerificationError.configuration }
        guard requiredCheckNames.count <= 50, Set(requiredCheckNames).count == requiredCheckNames.count,
              requiredCheckNames.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 200
                  && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines)
                  && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw GitHubCIVerificationError.requiredNames }
        try GitHubRequiredAppCheck.validate(appChecks)
        let guards = (requiredContexts ?? []).filter { $0 == Self.appCheckCompatibilityGuard }.count
        guard guards == (appChecks.isEmpty ? 0 : 1) else { throw GitHubCIVerificationError.requiredApps }
        let prGuards = (requiredContexts ?? []).filter { $0 == Self.pullRequestCompatibilityGuard }.count
        guard prGuards == (pullRequestNumber == nil ? 0 : 1),
              pullRequestNumber.map({ (1...2_147_483_647).contains($0) }) ?? true else { throw GitHubCIVerificationError.pullRequest }
        let autoGuards = (requiredContexts ?? []).filter { $0 == Self.automaticChecksCompatibilityGuard }.count
        guard autoGuards == (automaticRequiredChecks == true ? 1 : 0) else { throw GitHubCIVerificationError.requiredNames }
    }

    /// The first app-check release did not persist a downgrade guard. Rebuild
    /// only those routes; already guarded or unrelated routes remain unchanged.
    func addingMissingAppCheckGuard() throws -> Self? {
        guard !appChecks.isEmpty, !(requiredContexts ?? []).contains(Self.appCheckCompatibilityGuard) else { return nil }
        return try .init(repository: repository, branch: branch, tokenReference: tokenReference,
                         requiredContexts: requiredCheckNames, requiredAppChecks: appChecks, pullRequestNumber: pullRequestNumber,
                         automaticRequiredChecks: automaticRequiredChecks == true)
    }
}

public enum GitHubCIVerificationError: String, LocalizedError, Sendable {
    case configuration = "Enter a GitHub repository, exact branch and read token for CI verification."
    case requiredNames = "Enter up to 50 different check names, each at most 200 UTF-8 bytes, without control characters."
    case requiredApps = "Enter up to 50 different app checks as APP_ID:check name, one per line."
    case pullRequest = "Enter a valid pull request number between 1 and 2147483647."
    case unavailable = "GitHub CI verification is unavailable. No CI event was emitted."
    case response = "GitHub CI verification could not read a complete, consistent snapshot. No CI event was emitted."
    public var errorDescription: String? { rawValue }
}

struct GitHubCIVerificationResult: Sendable {
    let event: AutomationEvent
    let pending: Bool
    let pendingSHA: String?
    let verified: Bool
    let verifiedSHA: String?
}

/// Reads only github.com. No webhook-supplied host, URL or repository can direct
/// the token; a route must explicitly name the repository and branch first.
public struct GitHubCIVerifier: Sendable {
    private let session: URLSession
    public init(session: URLSession? = nil) {
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            configuration.timeoutIntervalForResource = 12
            self.session = URLSession(configuration: configuration)
        }
    }

    public func verify(event: AutomationEvent, request: AutomationHTTPRequest,
                       configuration: GitHubCIConfiguration, token: String) async throws -> AutomationEvent {
        try await verification(event: event, request: request, configuration: configuration, token: token).event
    }

    func verification(event: AutomationEvent, request: AutomationHTTPRequest,
                      configuration: GitHubCIConfiguration, token: String,
                      confirmingPreviousSnapshot: Bool = false) async throws -> GitHubCIVerificationResult {
        try configuration.validate()
        guard let object = try JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              var payload = try JSONSerialization.jsonObject(with: event.payloadJSON) as? [String: Any] else {
            throw GitHubCIVerificationError.response
        }
        let kind = request.headers["x-github-event"] ?? ""
        guard ["workflow_run", "check_suite", "check_run", "status"].contains(kind) else { return .init(event: event, pending: false, pendingSHA: nil, verified: false, verifiedSHA: nil) }
        // Configured CI never falls back to the individual workflow conclusion.
        payload["event"] = "unknown"
        func result(_ id: String = event.externalEventID, pendingSHA: String? = nil, verifiedSHA: String? = nil) throws -> GitHubCIVerificationResult {
            .init(event: .init(connectorID: event.connectorID, kind: event.kind, externalEventID: id,
                  payloadJSON: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), occurredAt: event.occurredAt),
                  pending: pendingSHA != nil, pendingSHA: pendingSHA, verified: verifiedSHA != nil, verifiedSHA: verifiedSHA)
        }
        guard let repository = (object["repository"] as? [String: Any])?["full_name"] as? String,
              repository.lowercased() == configuration.repository,
              let sha = candidate(kind: kind, object: object, configuration: configuration) else { return try result() }
        guard !token.isEmpty, token.utf8.count <= 4_096,
              token.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw GitHubCIVerificationError.unavailable
        }
        let api = GitHubCIReader(session: session, configuration: configuration, token: token)
        guard try await api.head() == sha else { return try result() }
        let required = configuration.automaticRequiredChecks == true ? try await api.requiredPolicy() : .init()
        // Two matching bounded snapshots catch a re-run or late status observed
        // during the read. This is not a promise that no future check can start.
        let first = try await api.snapshot(sha: sha, automaticPolicy: required)
        guard first.settled else { return try result(pendingSHA: sha) }
        if !confirmingPreviousSnapshot {
            if configuration.automaticRequiredChecks == true, try await api.requiredPolicy() != required {
                throw GitHubCIVerificationError.response
            }
            let second = try await api.snapshot(sha: sha, automaticPolicy: required)
            guard first == second else { throw GitHubCIVerificationError.response }
        }
        if configuration.automaticRequiredChecks == true, try await api.requiredPolicy() != required {
            throw GitHubCIVerificationError.response
        }
        guard try await api.head() == sha else { throw GitHubCIVerificationError.response }
        guard first.count > 0 else { return try result() }
        payload["event"] = configuration.pullRequestNumber == nil
            ? (first.failed ? "ci-failed" : "ci-passed") : (first.failed ? "pr-ci-failed" : "pr-ci-passed")
        payload["branch"] = configuration.branch
        payload["subjectPresent"] = true
        payload["ciVerification"] = ["headSHA": sha, "checkCount": first.count,
            "scope": configuration.pullRequestNumber == nil ? "reported-checks" : "pr-head-reported-checks"]
        if configuration.automaticRequiredChecks == true,
           var receipt = payload["ciVerification"] as? [String: Any] {
            receipt["requiredPolicy"] = "branch-protection-and-active-rulesets"
            payload["ciVerification"] = receipt
        }
        if let number = configuration.pullRequestNumber { payload["pullRequestNumber"] = number }
        let identity = [configuration.repository, configuration.branch, sha] + first.identities
            + configuration.requiredCheckNames.sorted().map { "required:" + $0 }
            + configuration.appChecks.sorted { ($0.name, $0.appID) < ($1.name, $1.appID) }
                .map { "required-app:\($0.appID):\($0.name)" }
            + (configuration.pullRequestNumber.map { ["pull-request:\($0)"] } ?? [])
            + (configuration.automaticRequiredChecks == true ? required.identities : [])
        let encoded = try JSONEncoder().encode(identity)
        let digest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        return try result("github-ci:" + digest, verifiedSHA: sha)
    }

    private func candidate(kind: String, object: [String: Any], configuration: GitHubCIConfiguration) -> String? {
        let value: String?
        if kind == "status" {
            guard ["success", "failure", "error"].contains(object["state"] as? String ?? "") else { return nil }
            value = object["sha"] as? String
        } else {
            guard object["action"] as? String == "completed", let source = object[kind] as? [String: Any],
                  source["status"] as? String == "completed" else { return nil }
            if kind == "workflow_run" {
                let expectedEvent = configuration.pullRequestNumber == nil ? "push" : "pull_request"
                guard source["event"] as? String == expectedEvent,
                      configuration.pullRequestNumber != nil || source["head_branch"] as? String == configuration.branch,
                      ((source["head_repository"] as? [String: Any])?["full_name"] as? String)?.lowercased()
                        == configuration.repository else { return nil }
            }
            value = source["head_sha"] as? String
        }
        guard let value, value.range(of: #"^[a-fA-F0-9]{40}$"#, options: .regularExpression) != nil else { return nil }
        return value.lowercased()
    }
}

private struct GitHubCISnapshot: Equatable {
    let settled: Bool
    let failed: Bool
    let count: Int
    let identities: [String]
}

private struct GitHubRequiredPolicy: Equatable {
    var names: Set<String> = []
    var apps: Set<GitHubRequiredAppCheck> = []
    var identities: [String] {
        ["automatic-branch-policy-v1"] + names.sorted().map { "policy-name:" + $0 }
            + apps.sorted { ($0.name, $0.appID) < ($1.name, $1.appID) }.map { "policy-app:\($0.appID):\($0.name)" }
    }
}

private struct GitHubCIReader {
    let session: URLSession
    let configuration: GitHubCIConfiguration
    let token: String

    /// Read both legacy branch protection and every active repository or
    /// organization ruleset. Missing app identity is never silently widened.
    func requiredPolicy() async throws -> GitHubRequiredPolicy {
        let (branchValue, branchLinks) = try await getJSON("branches", branch: configuration.branch)
        guard branchLinks.isEmpty, let branch = branchValue as? [String: Any],
              branch["name"] as? String == configuration.branch,
              let protected = branch["protected"] as? NSNumber, CFGetTypeID(protected) == CFBooleanGetTypeID(),
              let protection = branch["protection"] as? [String: Any],
              let status = protection["required_status_checks"] as? [String: Any],
              let contexts = status["contexts"] as? [String] else { throw GitHubCIVerificationError.response }
        var legacy = status
        if !contexts.isEmpty && status["checks"] == nil {
            let (detail, links) = try await getJSON("branches", branch: configuration.branch,
                suffix: "/protection/required_status_checks")
            guard links.isEmpty, let object = detail as? [String: Any],
                  let detailedContexts = object["contexts"] as? [String],
                  Set(detailedContexts) == Set(contexts) else { throw GitHubCIVerificationError.response }
            legacy = object
        }
        var policy = GitHubRequiredPolicy()
        try addLegacyChecks(legacy, into: &policy)
        for rule in try await branchRules() {
            guard let type = rule["type"] as? String else { throw GitHubCIVerificationError.response }
            guard type == "required_status_checks" else { continue }
            guard let parameters = rule["parameters"] as? [String: Any],
                  let checks = parameters["required_status_checks"] as? [[String: Any]] else {
                throw GitHubCIVerificationError.response
            }
            for check in checks {
                guard let name = check["context"] as? String else { throw GitHubCIVerificationError.response }
                try add(name: name, appValue: check["integration_id"], into: &policy)
            }
        }
        guard policy.names.count + policy.apps.count <= 100 else { throw GitHubCIVerificationError.response }
        return policy
    }

    private func addLegacyChecks(_ status: [String: Any], into policy: inout GitHubRequiredPolicy) throws {
        guard let contexts = status["contexts"] as? [String], Set(contexts).count == contexts.count else {
            throw GitHubCIVerificationError.response
        }
        if contexts.isEmpty && status["checks"] == nil { return }
        guard let checks = status["checks"] as? [[String: Any]], checks.count == contexts.count else {
            throw GitHubCIVerificationError.response
        }
        var seen: Set<String> = []
        for check in checks {
            guard let name = check["context"] as? String, contexts.contains(name), seen.insert(name).inserted,
                  check.keys.contains("app_id") else { throw GitHubCIVerificationError.response }
            try add(name: name, appValue: check["app_id"], into: &policy)
        }
    }

    private func add(name: String, appValue: Any?, into policy: inout GitHubRequiredPolicy) throws {
        guard !name.isEmpty, name.utf8.count <= 200, name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw GitHubCIVerificationError.response }
        guard let appValue, !(appValue is NSNull) else { policy.names.insert(name); return }
        guard let number = appValue as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.rounded() == number.doubleValue,
              number.doubleValue == -1 || (number.doubleValue > 0 && number.doubleValue <= 9_007_199_254_740_991) else {
            throw GitHubCIVerificationError.response
        }
        if number.intValue == -1 { policy.names.insert(name) }
        else { policy.apps.insert(.init(name: name, appID: number.intValue)) }
    }

    private func branchRules() async throws -> [[String: Any]] {
        var result: [[String: Any]] = []
        for page in 1...5 {
            let query = page == 1 ? "per_page=100" : "per_page=100&page=\(page)"
            let (value, link) = try await getJSON("rules/branches", branch: configuration.branch, query: query)
            guard let rules = value as? [[String: Any]], rules.count <= 100 else { throw GitHubCIVerificationError.response }
            result.append(contentsOf: rules)
            let next = try nextRulesPage(link, current: page)
            guard !next || rules.count == 100 else { throw GitHubCIVerificationError.response }
            guard next || rules.count < 100 else { throw GitHubCIVerificationError.response }
            if !next { return result }
        }
        throw GitHubCIVerificationError.response
    }

    private func nextRulesPage(_ header: String, current: Int) throws -> Bool {
        var relations: [String: Int] = [:]
        for part in header.split(separator: ",", omittingEmptySubsequences: true) {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard let match = item.wholeMatch(of: #/<([^>]+)>;\s*rel="(next|prev|first|last)"/#),
                  let url = URLComponents(string: String(match.1)), url.scheme == "https", url.host == "api.github.com",
                  url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
                  validLinkPath(url.path, path: "rules/branches/" + configuration.branch) else { throw GitHubCIVerificationError.response }
            let items = url.queryItems ?? [], relation = String(match.2)
            guard items.count == 2, items.filter({ $0.name == "per_page" && $0.value == "100" }).count == 1,
                  items.filter({ $0.name == "page" }).count == 1,
                  let number = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init),
                  (1...5).contains(number), relations.updateValue(number, forKey: relation) == nil else {
                throw GitHubCIVerificationError.response
            }
        }
        if let next = relations["next"], next != current + 1 { throw GitHubCIVerificationError.response }
        if let previous = relations["prev"], previous != current - 1 { throw GitHubCIVerificationError.response }
        if let first = relations["first"], first != 1 { throw GitHubCIVerificationError.response }
        if let last = relations["last"], last < current || (relations["next"] == nil && last != current) {
            throw GitHubCIVerificationError.response
        }
        guard current == 1 || relations["prev"] != nil else { throw GitHubCIVerificationError.response }
        return relations["next"] != nil
    }

    func head() async throws -> String {
        if let number = configuration.pullRequestNumber {
            let object = try await get("pulls/\(number)")
            guard integer(object["number"]) == number, object["state"] as? String == "open",
                  let base = object["base"] as? [String: Any], base["ref"] as? String == configuration.branch,
                  ((base["repo"] as? [String: Any])?["full_name"] as? String)?.lowercased() == configuration.repository,
                  let head = object["head"] as? [String: Any],
                  ((head["repo"] as? [String: Any])?["full_name"] as? String)?.lowercased() == configuration.repository,
                  let sha = head["sha"] as? String, sha.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil else {
                throw GitHubCIVerificationError.response
            }
            return sha
        }
        let object = try await get("git/ref/heads/" + configuration.branch)
        guard object["ref"] as? String == "refs/heads/" + configuration.branch,
              let commit = object["object"] as? [String: Any], commit["type"] as? String == "commit",
              let sha = commit["sha"] as? String, sha.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil
        else { throw GitHubCIVerificationError.response }
        return sha
    }

    func snapshot(sha: String, automaticPolicy: GitHubRequiredPolicy = .init()) async throws -> GitHubCISnapshot {
        let prefix = "commits/" + sha
        let (_, suites) = try await list(path: prefix + "/check-suites", key: "check_suites")
        let (_, checks) = try await list(path: prefix + "/check-runs", key: "check_runs", filter: "latest")
        let (combined, statuses) = try await list(path: prefix + "/status", key: "statuses", sha: sha)
        guard combined["sha"] as? String == sha,
              ((combined["repository"] as? [String: Any])?["full_name"] as? String)?.lowercased() == configuration.repository
        else { throw GitHubCIVerificationError.response }
        var settled = true, failed = false, identities: [String] = [], suiteIDs: Set<Int> = [], checkIDs: Set<Int> = []
        var expectedCounts: [Int: Int] = [:], actualCounts: [Int: Int] = [:], suiteFailures: Set<Int> = []
        var observedRequiredNames: Set<String> = []
        let requiredNames = Set(configuration.requiredCheckNames).union(automaticPolicy.names)
        let requiredApps = Set(configuration.appChecks).union(automaticPolicy.apps)
        var observedRequiredApps: Set<GitHubRequiredAppCheck> = []
        let passing: Set<String> = ["success", "neutral", "skipped"]
        let failing: Set<String> = ["failure", "timed_out", "cancelled", "action_required", "stale", "startup_failure"]
        let running: Set<String> = ["queued", "in_progress", "waiting", "requested", "pending"]
        for suite in suites {
            guard let id = integer(suite["id"]), suiteIDs.insert(id).inserted, suite["head_sha"] as? String == sha,
                  let status = suite["status"] as? String, status == "completed" || running.contains(status),
                  let count = integer(suite["latest_check_runs_count"], minimum: 0), count <= 500
            else { throw GitHubCIVerificationError.response }
            expectedCounts[id] = count
            settled = settled && status == "completed"
            let conclusion = suite["conclusion"] as? String ?? ""
            if status == "completed" {
                guard passing.contains(conclusion) || failing.contains(conclusion) else { throw GitHubCIVerificationError.response }
                if failing.contains(conclusion) { suiteFailures.insert(id); failed = true }
            }
            identities.append("suite:\(id):\(status):\(conclusion):\(count)")
        }
        for check in checks {
            guard let id = integer(check["id"]), checkIDs.insert(id).inserted, check["head_sha"] as? String == sha,
                  let suiteID = integer((check["check_suite"] as? [String: Any])?["id"]), suiteIDs.contains(suiteID),
                  let status = check["status"] as? String, status == "completed" || running.contains(status)
            else { throw GitHubCIVerificationError.response }
            actualCounts[suiteID, default: 0] += 1
            if !requiredNames.isEmpty || !requiredApps.isEmpty {
                guard let name = check["name"] as? String, !name.isEmpty, name.utf8.count <= 1_024,
                      name.rangeOfCharacter(from: .controlCharacters) == nil else { throw GitHubCIVerificationError.response }
                if requiredNames.contains(name) { observedRequiredNames.insert(name) }
                identities.append("check-name:\(id):\(name)")
                if !requiredApps.isEmpty {
                    let appID = integer((check["app"] as? [String: Any])?["id"])
                    if let appID { observedRequiredApps.insert(.init(name: name, appID: appID)) }
                    identities.append("check-app:\(id):\(appID.map(String.init) ?? "missing")")
                }
            }
            if status != "completed" { settled = false; identities.append("check:\(id):\(status)"); continue }
            guard let conclusion = check["conclusion"] as? String, passing.contains(conclusion) || failing.contains(conclusion)
            else { throw GitHubCIVerificationError.response }
            failed = failed || failing.contains(conclusion)
            identities.append("check:\(id):\(conclusion)")
        }
        guard expectedCounts.allSatisfy({ actualCounts[$0.key, default: 0] == $0.value }) else {
            throw GitHubCIVerificationError.response
        }
        var contexts: Set<String> = [], anyPending = false, anyFailure = false
        for status in statuses {
            guard let id = integer(status["id"]), let context = status["context"] as? String,
                  !context.isEmpty, context.utf8.count <= 1_024, contexts.insert(context.lowercased()).inserted,
                  let state = status["state"] as? String, ["pending", "success", "error", "failure"].contains(state)
            else { throw GitHubCIVerificationError.response }
            if requiredNames.contains(context) { observedRequiredNames.insert(context) }
            anyPending = anyPending || state == "pending"; anyFailure = anyFailure || ["error", "failure"].contains(state)
            identities.append("status:\(id):\(context):\(state)")
        }
        let expected = anyFailure ? "failure" : (anyPending || statuses.isEmpty ? "pending" : "success")
        guard combined["state"] as? String == expected else { throw GitHubCIVerificationError.response }
        settled = settled && !anyPending && requiredNames.isSubset(of: observedRequiredNames)
            && requiredApps.isSubset(of: observedRequiredApps)
        failed = failed || anyFailure
        // A suite can fail before creating any check run (for example startup
        // failure). Keep that terminal failure instead of treating it as no CI.
        let emptyFailures = suiteFailures.filter { actualCounts[$0, default: 0] == 0 }.count
        return .init(settled: settled, failed: failed, count: checks.count + statuses.count + emptyFailures, identities: identities.sorted())
    }

    private func integer(_ value: Any?, minimum: Int = 1) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.rounded() == number.doubleValue, number.doubleValue >= Double(minimum),
              number.doubleValue <= 9_007_199_254_740_991 else { return nil }
        return number.intValue
    }
    /// Bounded pages are generated locally rather than followed from Link. A
    /// changing total, missing page, duplicate item or changed status summary
    /// invalidates the entire snapshot; the caller also compares two snapshots.
    private func list(path: String, key: String, filter: String? = nil, sha: String? = nil) async throws -> ([String: Any], [[String: Any]]) {
        var all: [[String: Any]] = [], first: [String: Any]?, total: Int?
        for page in 1...5 {
            var query = "per_page=100"
            if let filter { query += "&filter=" + filter }
            if page > 1 { query += "&page=\(page)" }
            let (object, link) = try await getPage(path, query: query)
            guard let count = integer(object["total_count"], minimum: 0), count <= 500,
                  total == nil || total == count,
                  let entries = object[key] as? [[String: Any]],
                  entries.count == min(100, max(0, count - (page - 1) * 100)) else {
                throw GitHubCIVerificationError.response
            }
            let pages = max(1, (count + 99) / 100)
            try validateLinks(link, path: path, filter: filter, page: page, pages: pages)
            if let sha {
                guard object["sha"] as? String == sha,
                      ((object["repository"] as? [String: Any])?["full_name"] as? String)?.lowercased() == configuration.repository,
                      first == nil || object["state"] as? String == first?["state"] as? String else {
                    throw GitHubCIVerificationError.response
                }
            }
            if first == nil { first = object; total = count }
            all.append(contentsOf: entries)
            if page == pages { return (objectForFirst(first), all) }
        }
        throw GitHubCIVerificationError.response
    }

    private func objectForFirst(_ object: [String: Any]?) -> [String: Any] { object ?? [:] }

    private func validateLinks(_ header: String, path: String, filter: String?, page: Int, pages: Int) throws {
        var relations: Set<String> = []
        if !header.isEmpty {
            for part in header.split(separator: ",", omittingEmptySubsequences: false) {
                let item = part.trimmingCharacters(in: .whitespaces)
                guard let match = item.wholeMatch(of: #/<([^>]+)>;\s*rel="(next|prev|first|last)"/#),
                      let components = URLComponents(string: String(match.1)),
                      components.scheme == "https", components.host == "api.github.com", components.port == nil,
                      components.user == nil, components.password == nil, components.fragment == nil,
                      validLinkPath(components.path, path: path) else {
                    throw GitHubCIVerificationError.response
                }
                let relation = String(match.2), items = components.queryItems ?? []
                guard relations.insert(relation).inserted,
                      items.count == (filter == nil ? 2 : 3),
                      items.filter({ $0.name == "per_page" && $0.value == "100" }).count == 1,
                      (filter == nil || items.filter({ $0.name == "filter" && $0.value == filter }).count == 1),
                      let number = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init),
                      items.filter({ $0.name == "page" }).count == 1,
                      number == (relation == "next" ? page + 1 : relation == "prev" ? page - 1 : relation == "first" ? 1 : pages),
                      number >= 1, number <= pages else { throw GitHubCIVerificationError.response }
            }
        }
        guard relations.contains("next") == (page < pages), relations.contains("prev") == (page > 1) else {
            throw GitHubCIVerificationError.response
        }
    }

    private func validLinkPath(_ candidate: String, path: String) -> Bool {
        if candidate == "/repos/" + configuration.repository + "/" + path { return true }
        // GitHub may canonicalize repository links to /repositories/<id>/... .
        // Links are checked only; requests always use the configured repo path.
        let prefix = "/repositories/", suffix = "/" + path
        guard candidate.hasPrefix(prefix), candidate.hasSuffix(suffix) else { return false }
        let id = candidate.dropFirst(prefix.count).dropLast(suffix.count)
        return !id.isEmpty && id.count <= 20 && id.first != "0" && id.allSatisfy { $0.isASCII && $0.isNumber }
    }
    private func get(_ path: String, query: String? = nil) async throws -> [String: Any] {
        let (object, link) = try await getPage(path, query: query)
        guard link.isEmpty else { throw GitHubCIVerificationError.response }
        return object
    }
    private func getPage(_ path: String, query: String? = nil) async throws -> ([String: Any], String) {
        let (value, link) = try await getJSON(path, query: query)
        guard let object = value as? [String: Any] else { throw GitHubCIVerificationError.response }
        return (object, link)
    }

    private func getJSON(_ path: String, branch: String? = nil, suffix: String = "", query: String? = nil) async throws -> (Any, String) {
        try Task.checkCancellation()
        var components = URLComponents()
        components.scheme = "https"; components.host = "api.github.com"
        components.path = "/repos/" + configuration.repository + "/" + path
        if let branch {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "/%?#")
            guard let encoded = branch.addingPercentEncoding(withAllowedCharacters: allowed) else { throw GitHubCIVerificationError.configuration }
            components.percentEncodedPath += "/" + encoded + suffix
        } else if !suffix.isEmpty { throw GitHubCIVerificationError.configuration }
        components.percentEncodedQuery = query
        guard let url = components.url else { throw GitHubCIVerificationError.configuration }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: GitHubCINoRedirect())
            guard let response = response as? HTTPURLResponse, response.statusCode == 200, response.url == url,
                  response.expectedContentLength <= 1_048_576 else {
                throw GitHubCIVerificationError.response
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 1_048_576 else { throw GitHubCIVerificationError.response }
                data.append(byte)
            }
            let object = try JSONSerialization.jsonObject(with: data)
            return (object, response.value(forHTTPHeaderField: "Link") ?? "")
        } catch is CancellationError { throw CancellationError() }
        catch { throw GitHubCIVerificationError.response } // Never expose a token, URL body or remote error in audit.
    }
}

private final class GitHubCINoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
