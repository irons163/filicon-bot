import CryptoKit
import Foundation
import XCTest
@testable import FiliconAccount

private final class TeamsIdentityFixtureState: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var bodies: [Data] = []
    private var waiting = false
    private var organizationStatus: Int?
    let release = DispatchSemaphore(value: 0)
    func record(_ request: URLRequest, body: Data) { lock.lock(); requests.append(request); bodies.append(body); lock.unlock() }
    func all() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    func allBodies() -> [Data] { lock.lock(); defer { lock.unlock() }; return bodies }
    func markWaiting() { lock.lock(); waiting = true; lock.unlock() }
    func isWaiting() -> Bool { lock.lock(); defer { lock.unlock() }; return waiting }
    func failNextOrganizationLookup(with status: Int) {
        lock.withLock { organizationStatus = status }
    }
    func takeOrganizationStatus() -> Int? {
        lock.withLock {
            defer { organizationStatus = nil }
            return organizationStatus
        }
    }
    func reset() {
        lock.lock(); requests.removeAll(); bodies.removeAll(); waiting = false; organizationStatus = nil; lock.unlock()
        while release.wait(timeout: .now()) == .success {}
    }
}

private final class TeamsIdentityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value.addTimeInterval(seconds); lock.unlock() }
}

private actor TeamsTestSessionCache: AccountSecretStore {
    private var records: [String: Data] = [:]
    private var heldWrite: CheckedContinuation<Void, Never>?
    private let holdsWrites: Bool

    init(holdsWrites: Bool = false) { self.holdsWrites = holdsWrites }

    func read(_ key: String) -> Data? { records[key] }
    func write(_ value: Data, for key: String) async {
        if holdsWrites { await withCheckedContinuation { heldWrite = $0 } }
        records[key] = value
    }
    func delete(_ key: String) { records.removeValue(forKey: key) }

    var isWriting: Bool { heldWrite != nil }
    var count: Int { records.count }
    func releaseWrite() { heldWrite?.resume(); heldWrite = nil }

    func replaceSavedUser(with userID: UUID) throws {
        guard let (key, bytes) = records.first,
              var document = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw MicrosoftTeamsIdentityError.invalidResponse
        }
        document["userID"] = userID.uuidString
        records[key] = try JSONSerialization.data(withJSONObject: document)
    }
}

private final class TeamsIdentityURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = TeamsIdentityFixtureState()
    private let stopped = NSLock()
    private var didStop = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let isToken = url.host == "login.microsoftonline.com"
        let body = request.httpBody ?? Self.read(request.httpBodyStream)
        Self.state.record(request, body: body)
        let components = URLComponents(string: "?" + String(decoding: body, as: UTF8.self))
        let code = components?.queryItems?.first(where: { $0.name == "code" })?.value ?? ""
        let bearer = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let mode = isToken ? code : String(bearer.dropFirst("Bearer fixture-".count))
        if mode == "pause" && isToken {
            Self.state.markWaiting()
            DispatchQueue.global().async { [self] in
                _ = Self.state.release.wait(timeout: .now() + 10)
                stopped.lock(); let done = didStop; stopped.unlock()
                if !done { respond(status: 200, body: Self.token("pause")) }
            }
            return
        }
        if isToken {
            switch mode {
            case "redirect": respond(status: 302, body: "{}", headers: ["Location": "https://attacker.invalid/steal"])
            case "unauthorized": respond(status: 401, body: #"{"error":"secret-should-not-leak"}"#)
            case "large": respond(status: 200, body: String(repeating: "x", count: 65_537))
            case "bad-token": respond(status: 200, body: #"{"access_token":"bad token","token_type":"Bearer","expires_in":3600}"#)
            case "bad-padding": respond(status: 200, body: #"{"access_token":"fixture=bad","token_type":"Bearer","expires_in":3600}"#)
            case "bad-punctuation": respond(status: 200, body: #"{"access_token":"fixture,bad","token_type":"Bearer","expires_in":3600}"#)
            case "padding-only": respond(status: 200, body: #"{"access_token":"==","token_type":"Bearer","expires_in":3600}"#)
            case "bad-expiry": respond(status: 200, body: #"{"access_token":"fixture-bad-expiry","token_type":"Bearer","expires_in":0}"#)
            default: respond(status: 200, body: Self.token(mode))
            }
        } else if url.path == "/v1.0/me" {
            let id = mode == "bad-user" ? "not-a-uuid" : "cccccccc-0000-0000-0000-000000000001"
            respond(status: 200, body: "{\"id\":\"\(id)\"}")
        } else if url.path == "/v1.0/organization" {
            if let status = Self.state.takeOrganizationStatus() {
                respond(status: status, body: "{}")
                return
            }
            switch mode {
            case "wrong-tenant": respond(status: 200, body: #"{"value":[{"id":"dddddddd-0000-0000-0000-000000000001"}]}"#)
            case "multiple": respond(status: 200, body: #"{"value":[{"id":"aaaaaaaa-0000-0000-0000-000000000001"},{"id":"aaaaaaaa-0000-0000-0000-000000000001"}]}"#)
            case "next-link": respond(status: 200, body: #"{"value":[{"id":"aaaaaaaa-0000-0000-0000-000000000001"}],"@odata.nextLink":"https://attacker.invalid"}"#)
            default: respond(status: 200, body: #"{"value":[{"id":"aaaaaaaa-0000-0000-0000-000000000001"}]}"#)
            }
        } else { respond(status: 404, body: "{}") }
    }
    override func stopLoading() { stopped.lock(); didStop = true; stopped.unlock() }
    private func respond(status: Int, body: String, headers: [String: String] = [:]) {
        var values = headers; values["Content-Type"] = "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: values)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    private static func token(_ code: String) -> String {
        "{\"access_token\":\"fixture-\(code)\",\"token_type\":\"Bearer\",\"expires_in\":3600}"
    }
    private static func read(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open(); defer { stream.close() }
        var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&bytes, maxLength: bytes.count)
            if n <= 0 { break }; data.append(bytes, count: n)
        }
        return data
    }
}

final class MicrosoftTeamsIdentityTests: XCTestCase, @unchecked Sendable {
    private let tenant = UUID(uuidString: "aaaaaaaa-0000-0000-0000-000000000001")!
    private let client = UUID(uuidString: "bbbbbbbb-0000-0000-0000-000000000001")!
    private let user = UUID(uuidString: "cccccccc-0000-0000-0000-000000000001")!
    private let callback = URL(string: "http://127.0.0.1:39871/oauth/callback")!

    override func setUp() { super.setUp(); TeamsIdentityURLProtocol.state.reset() }
    private func coordinator(now: @escaping @Sendable () -> Date = Date.init, cache: TeamsTestSessionCache? = nil)
        -> MicrosoftTeamsIdentityCoordinator {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TeamsIdentityURLProtocol.self]
        return MicrosoftTeamsIdentityCoordinator(session: URLSession(configuration: configuration), now: now, sessionCache: cache)
    }
    private func callback(_ state: String, code: String = "good") -> URL {
        URL(string: "\(callback.absoluteString)?code=\(code)&state=\(state)")!
    }

    func testCachedSessionRevalidatesGraphAndRestoresTheOriginalLeaseAndExpiry() async throws {
        let cache = TeamsTestSessionCache(), clock = TeamsIdentityClock()
        let context = MicrosoftTeamsSessionCacheContext(id: UUID(), hostLoginRevision: UUID())
        let one = coordinator(now: clock.now, cache: cache)
        let authorization = try await one.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let original = try await one.complete(callbackURL: callback(authorization.state), accountID: "account-a", cacheContext: context)
        let oldLease = try await one.lease(for: original, accountID: "account-a")
        let count = await cache.count
        XCTAssertEqual(count, 1)
        await one.invalidate()
        clock.advance(10)
        let two = coordinator(now: clock.now, cache: cache)
        let wrongRevision = try await two.restore(accountID: "account-a",
            cacheContext: .init(id: context.id, hostLoginRevision: UUID()))
        let wrongAccount = try await two.restore(accountID: "account-b", cacheContext: context)
        XCTAssertNil(wrongRevision); XCTAssertNil(wrongAccount)
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 3)

        for status in [408, 429, 503] {
            TeamsIdentityURLProtocol.state.failNextOrganizationLookup(with: status)
            do {
                _ = try await two.restore(accountID: "account-a", cacheContext: context)
                XCTFail("Graph failure \(status) restored the session prematurely")
            } catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .network) }
        }
        let retainedCount = await cache.count
        XCTAssertEqual(retainedCount, 1)
        let restoredValue = try await two.restore(accountID: "account-a", cacheContext: context)
        let restored = try XCTUnwrap(restoredValue)
        let lease = try await two.lease(for: restored, accountID: "account-a")
        XCTAssertEqual(lease.id, oldLease.id)
        XCTAssertEqual(restored.expiresAt, original.expiresAt)
        XCTAssertEqual(restored.userID, original.userID)
        let hosts = TeamsIdentityURLProtocol.state.all().suffix(2).map { $0.url?.host }
        XCTAssertEqual(hosts, ["graph.microsoft.com", "graph.microsoft.com"])
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 11)

        clock.advance(3600)
        let expired = try await coordinator(now: clock.now, cache: cache).restore(accountID: "account-a", cacheContext: context)
        XCTAssertNil(expired)
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 11)
    }

    func testCachedUserCannotOverrideGraphAndDiscardPreventsRestoration() async throws {
        let cache = TeamsTestSessionCache()
        let context = MicrosoftTeamsSessionCacheContext(id: UUID(), hostLoginRevision: UUID())
        let one = coordinator(cache: cache)
        let authorization = try await one.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        _ = try await one.complete(callbackURL: callback(authorization.state), accountID: "account-a", cacheContext: context)
        try await cache.replaceSavedUser(with: UUID())
        let replacement = coordinator(cache: cache)
        do {
            _ = try await replacement.restore(accountID: "account-a", cacheContext: context)
            XCTFail("A stored user ID replaced the Graph identity")
        } catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .authorizationRejected) }
        try await replacement.discardCachedSession(context)
        let discarded = try await coordinator(cache: cache).restore(accountID: "account-a", cacheContext: context)
        XCTAssertNil(discarded)
    }

    func testDiscardWaitsForAnInFlightCacheWrite() async throws {
        let cache = TeamsTestSessionCache(holdsWrites: true)
        let context = MicrosoftTeamsSessionCacheContext(id: UUID(), hostLoginRevision: UUID())
        let one = coordinator(cache: cache)
        let authorization = try await one.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let login = Task {
            try await one.complete(callbackURL: self.callback(authorization.state), accountID: "account-a", cacheContext: context)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await cache.isWriting), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let isWriting = await cache.isWriting
        XCTAssertTrue(isWriting)
        let discard = Task { try await one.discardCachedSession(context) }
        // Once the original lease generation changes, the held write can
        // finish. The discarded login must never publish an active identity.
        let writeRelease = Task { try await Task.sleep(for: .milliseconds(30)); await cache.releaseWrite() }
        try await discard.value
        try await writeRelease.value
        do { _ = try await login.value; XCTFail("A forgotten sign-in was activated") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
        let count = await cache.count
        XCTAssertEqual(count, 0)
    }

    func testPKCEUsesOnlyFixedMicrosoftEndpointsAndVerifiesUserAndTenant() async throws {
        let coordinator = coordinator()
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let url = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(url.host, "login.microsoftonline.com")
        XCTAssertEqual(url.path, "/\(tenant.uuidString.lowercased())/oauth2/v2.0/authorize")
        let values = Dictionary(uniqueKeysWithValues: try XCTUnwrap(url.queryItems).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["state"], request.state)
        XCTAssertEqual(values["scope"], "https://graph.microsoft.com/User.Read")
        XCTAssertEqual(values["code_challenge_method"], "S256")
        XCTAssertNil(values["client_secret"])
        let identity = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a")
        XCTAssertEqual(identity.tenantID, tenant); XCTAssertEqual(identity.userID, user); XCTAssertEqual(identity.accountID, "account-a")
        let current = await coordinator.isCurrent(identity, accountID: "account-a")
        let wrongAccount = await coordinator.isCurrent(identity, accountID: "other")
        XCTAssertTrue(current); XCTAssertFalse(wrongAccount)
        let requests = TeamsIdentityURLProtocol.state.all()
        XCTAssertEqual(requests.count, 3)
        let token = try XCTUnwrap(requests.first), body = try XCTUnwrap(TeamsIdentityURLProtocol.state.allBodies().first)
        let form = try XCTUnwrap(URLComponents(string: "?" + String(decoding: body, as: UTF8.self))?.queryItems)
        let verifier = try XCTUnwrap(form.first(where: { $0.name == "code_verifier" })?.value)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(values["code_challenge"], challenge)
        XCTAssertEqual(token.url?.host, "login.microsoftonline.com")
        XCTAssertEqual(token.url?.path, "/\(tenant.uuidString.lowercased())/oauth2/v2.0/token")
        XCTAssertNil(token.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(token.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        for request in requests.dropFirst() {
            XCTAssertEqual(request.url?.host, "graph.microsoft.com")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-good")
            XCTAssertFalse(request.httpShouldHandleCookies)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        }
        await coordinator.invalidate()
        let invalidated = await coordinator.isCurrent(identity, accountID: "account-a")
        XCTAssertFalse(invalidated)
    }

    func testRejectsMismatchedCallbackBeforeNetworkAndConsumesSuccessfulCodeOnce() async throws {
        let coordinator = coordinator()
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        for url in [URL(string: "http://127.0.0.1:39872/oauth/callback?code=good&state=\(request.state)")!,
                    URL(string: "\(callback)?code=good&state=wrong")!,
                    URL(string: "\(callback)?code=good&code=other&state=\(request.state)")!,
                    URL(string: "\(callback)?code=good&code&state=\(request.state)")!,
                    URL(string: "\(callback)?code=good&state=\(request.state)&state")!,
                    URL(string: "\(callback)?code=good&state=\(request.state)#fragment")!,
                    URL(string: "\(callback)?code=good&state=\(request.state)&error=denied")!] {
            do { _ = try await coordinator.complete(callbackURL: url, accountID: "account-a"); XCTFail("Invalid callback accepted") }
            catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .invalidCallback) }
        }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.all().isEmpty)
        _ = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a")
        do { _ = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a"); XCTFail("Code replay accepted") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
    }

    func testRejectsUntrustedResponsesWithoutExposingBodyOrCredentials() async throws {
        for mode in ["redirect", "unauthorized", "large", "bad-token", "bad-padding", "bad-punctuation", "padding-only", "bad-expiry", "bad-user", "wrong-tenant", "multiple", "next-link"] {
            let coordinator = coordinator()
            let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
            do {
                _ = try await coordinator.complete(callbackURL: callback(request.state, code: mode), accountID: "account-a")
                XCTFail("Invalid \(mode) response accepted")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("secret-should-not-leak"))
                XCTAssertFalse(error.localizedDescription.contains("fixture-"))
            }
        }
        XCTAssertFalse(TeamsIdentityURLProtocol.state.all().contains { $0.url?.host == "attacker.invalid" })
    }

    func testInvalidationDuringTokenExchangeCannotRestoreOldIdentity() async throws {
        let coordinator = coordinator()
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let task = Task { try await coordinator.complete(callbackURL: callback(request.state, code: "pause"), accountID: "account-a") }
        defer { TeamsIdentityURLProtocol.state.release.signal(); task.cancel() }
        for _ in 0..<300 {
            if TeamsIdentityURLProtocol.state.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.isWaiting())
        await coordinator.invalidate()
        TeamsIdentityURLProtocol.state.release.signal()
        do { _ = try await task.value; XCTFail("Invalidated account cannot regain a Microsoft identity") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 1)
    }

    func testReplacingInFlightAttemptCannotRestoreOldIdentity() async throws {
        let coordinator = coordinator()
        let first = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let task = Task { try await coordinator.complete(callbackURL: callback(first.state, code: "pause"), accountID: "account-a") }
        defer { TeamsIdentityURLProtocol.state.release.signal(); task.cancel() }
        for _ in 0..<300 {
            if TeamsIdentityURLProtocol.state.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.isWaiting())
        let second = try await coordinator.begin(accountID: "account-b", tenantID: tenant, clientID: client, redirectURI: callback)
        TeamsIdentityURLProtocol.state.release.signal()
        do { _ = try await task.value; XCTFail("Replaced attempt accepted") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 1)
        let identity = try await coordinator.complete(callbackURL: callback(second.state), accountID: "account-b")
        XCTAssertEqual(identity.accountID, "account-b")
    }

    func testExpiryDuringTokenExchangeStopsGraphRequests() async throws {
        let clock = TeamsIdentityClock(), coordinator = coordinator(now: { clock.now() })
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback, validFor: 3)
        let task = Task { try await coordinator.complete(callbackURL: callback(request.state, code: "pause"), accountID: "account-a") }
        defer { TeamsIdentityURLProtocol.state.release.signal(); task.cancel() }
        for _ in 0..<300 {
            if TeamsIdentityURLProtocol.state.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.isWaiting())
        clock.advance(3)
        TeamsIdentityURLProtocol.state.release.signal()
        do { _ = try await task.value; XCTFail("Expired attempt accepted") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .expired) }
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 1)
    }

    func testCancellationDuringTokenExchangeStopsGraphRequests() async throws {
        let coordinator = coordinator()
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let task = Task { try await coordinator.complete(callbackURL: callback(request.state, code: "pause"), accountID: "account-a") }
        defer { TeamsIdentityURLProtocol.state.release.signal(); task.cancel() }
        for _ in 0..<300 {
            if TeamsIdentityURLProtocol.state.isWaiting() { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.isWaiting())
        task.cancel()
        TeamsIdentityURLProtocol.state.release.signal()
        do { _ = try await task.value; XCTFail("Cancelled attempt accepted") }
        catch { XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)") }
        XCTAssertEqual(TeamsIdentityURLProtocol.state.all().count, 1)
    }

    func testRejectsInvalidConfigurationAndAccountSwitchBeforeTokenRequest() async throws {
        let coordinator = coordinator()
        for redirect in [URL(string: "https://example.com/oauth/callback")!, URL(string: "http://localhost:39871/oauth/callback")!,
                         URL(string: "http://127.0.0.1:39871/other")!] {
            do { _ = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: redirect); XCTFail("Unsafe redirect accepted") }
            catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .invalidConfiguration) }
        }
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        do { _ = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-b"); XCTFail("Account switched") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.all().isEmpty)
    }

    func testExpiredAttemptAndIdentityCannotReviveAfterClockRewind() async throws {
        let clock = TeamsIdentityClock(), coordinator = coordinator(now: { clock.now() })
        let expired = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback, validFor: 3)
        clock.advance(3)
        do { _ = try await coordinator.complete(callbackURL: callback(expired.state), accountID: "account-a"); XCTFail("Expired attempt accepted") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .expired) }
        XCTAssertTrue(TeamsIdentityURLProtocol.state.all().isEmpty)
        clock.advance(-3)
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let identity = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a")
        clock.advance(3600)
        let expiredIdentity = await coordinator.isCurrent(identity, accountID: "account-a")
        XCTAssertFalse(expiredIdentity)
        clock.advance(-3600)
        let rewound = await coordinator.isCurrent(identity, accountID: "account-a")
        XCTAssertFalse(rewound)
    }

    func testAccountSwitchAndNewAttemptRetirePriorIdentity() async throws {
        let coordinator = coordinator()
        let first = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let identity = try await coordinator.complete(callbackURL: callback(first.state), accountID: "account-a")
        let switched = await coordinator.isCurrent(identity, accountID: "account-b")
        let switchedBack = await coordinator.isCurrent(identity, accountID: "account-a")
        XCTAssertFalse(switched); XCTAssertFalse(switchedBack)
        let second = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let current = try await coordinator.complete(callbackURL: callback(second.state), accountID: "account-a")
        _ = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let replaced = await coordinator.isCurrent(current, accountID: "account-a")
        XCTAssertFalse(replaced)
    }

    func testIdentityLeaseFencesAccountUserTenantExpiryAndReplacement() async throws {
        let clock = TeamsIdentityClock(), coordinator = coordinator(now: { clock.now() })
        let first = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let identity = try await coordinator.complete(callbackURL: callback(first.state), accountID: "account-a")
        let lease = try await coordinator.lease(for: identity, accountID: "account-a")
        var committed = false
        try lease.commit(accountID: "account-a", tenantID: tenant, userID: user) { committed = true }
        XCTAssertTrue(committed)
        XCTAssertThrowsError(try lease.commit(accountID: "account-b", tenantID: tenant, userID: user) {})
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: client, userID: user) {})
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: tenant, userID: client) {})
        clock.advance(3600)
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: tenant, userID: user) {})
        clock.advance(-3600)
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: tenant, userID: user) {})
        let second = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let newIdentity = try await coordinator.complete(callbackURL: callback(second.state), accountID: "account-a")
        let replacement = try await coordinator.lease(for: newIdentity, accountID: "account-a")
        XCTAssertNotEqual(lease.id, replacement.id)
        await coordinator.invalidate()
        XCTAssertThrowsError(try replacement.commit(accountID: "account-a", tenantID: tenant, userID: user) {})
    }

    func testHostExpiryCanOnlyShortenLeaseAndCannotReviveAfterClockRewind() async throws {
        let clock = TeamsIdentityClock(), coordinator = coordinator(now: { clock.now() })
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let identity = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a")
        let lease = try await coordinator.lease(for: identity, accountID: "account-a")
        lease.restrictToHostExpiry(clock.now().addingTimeInterval(10))
        lease.restrictToHostExpiry(clock.now().addingTimeInterval(1000))
        clock.advance(10)
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: tenant, userID: user) {})
        clock.advance(-10)
        XCTAssertThrowsError(try lease.commit(accountID: "account-a", tenantID: tenant, userID: user) {})
    }

    func testDirectHostRevocationCannotIssueAnotherLease() async throws {
        let coordinator = coordinator()
        let request = try await coordinator.begin(accountID: "account-a", tenantID: tenant, clientID: client, redirectURI: callback)
        let identity = try await coordinator.complete(callbackURL: callback(request.state), accountID: "account-a")
        let lease = try await coordinator.lease(for: identity, accountID: "account-a")
        lease.invalidate()
        let current = await coordinator.isCurrent(identity, accountID: "account-a")
        XCTAssertFalse(current)
        do { _ = try await coordinator.lease(for: identity, accountID: "account-a"); XCTFail("Revoked identity was revived") }
        catch { XCTAssertEqual(error as? MicrosoftTeamsIdentityError, .superseded) }
    }
}
