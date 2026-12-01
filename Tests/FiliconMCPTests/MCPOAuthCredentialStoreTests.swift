import Foundation
import XCTest
@testable import FiliconMCP

private actor OAuthTestVault {
    private var values: [String: String] = [:]
    private var failNextWrite = false
    private var failAfterWrite = false
    func read(_ key: String) throws -> String {
        guard let value = values[key] else { throw MCPError.unavailable("missing fixture credential") }
        return value
    }
    func write(_ key: String, _ value: String) throws {
        if failNextWrite { failNextWrite = false; throw MCPError.unavailable("injected vault failure") }
        values[key] = value
        if failAfterWrite { failAfterWrite = false; throw MCPError.unavailable("injected ambiguous vault failure") }
    }
    func remove(_ key: String) { values.removeValue(forKey: key) }
    func failWrite() { failNextWrite = true }
    func failAfterWriting() { failAfterWrite = true }
    func contains(_ key: String) -> Bool { values[key] != nil }
}

private actor OAuthRefreshTransport: MCPOAuthTokenTransport {
    private var responses: [String]
    private var continuation: CheckedContinuation<Void, Never>?
    private var paused = false
    private(set) var requests: [URLRequest] = []
    private(set) var entered = false
    init(_ responses: [String]) { self.responses = responses }
    func pause() { paused = true }
    func release() { paused = false; continuation?.resume(); continuation = nil }
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        requests.append(request)
        if paused { entered = true; await withCheckedContinuation { continuation = $0 } }
        guard !responses.isEmpty else { throw MCPError.unavailable("unexpected refresh") }
        return .init(statusCode: 200, finalURL: expectedEndpoint, body: Data(responses.removeFirst().utf8))
    }
}

private struct OAuthErrorResponseTransport: MCPOAuthTokenTransport {
    let error: String
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        .init(statusCode: 400, finalURL: expectedEndpoint,
              body: try JSONSerialization.data(withJSONObject: ["error": error]))
    }
}

private final class OAuthTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ value: TimeInterval) { lock.lock(); date.addTimeInterval(value); lock.unlock() }
}

final class MCPOAuthCredentialStoreTests: XCTestCase {
    private let endpoint = URL(string: "https://auth.example.test/token?tenant=fixture")!
    private let reference = "keychain:test-refresh"
    private func makeStore(vault: OAuthTestVault, transport: OAuthRefreshTransport, clock: OAuthTestClock) -> MCPOAuthCredentialStore {
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(), transport: transport, now: { clock.now() })
        return MCPOAuthCredentialStore(read: { try await vault.read($0) }, write: { try await vault.write($0, $1) },
                                       remove: { await vault.remove($0) }, flow: flow, now: { clock.now() })
    }
    private func initial(_ expiry: TimeInterval? = 100) -> MCPOAuthToken {
        .init(accessToken: "access-old", refreshToken: "refresh-old", tokenType: "Bearer", scope: nil, expiresIn: expiry)
    }
    private func waitForExchange(_ transport: OAuthRefreshTransport) async throws {
        for _ in 0..<500 { if await transport.entered { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Refresh did not start")
    }
    private func parameters(_ request: URLRequest) -> [String: String] {
        let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        let query = URLComponents(string: "https://fixture.test/?\(text)")?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
    }

    func testExpiryRotatesAndRestoresCredentialAfterRestart() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock()
        let transport = OAuthRefreshTransport([
            #"{"access_token":"access-new","refresh_token":"refresh-new","token_type":"Bearer","expires_in":100}"#,
            #"{"access_token":"access-later","token_type":"Bearer","expires_in":100}"#,
        ])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOAuth(initial(), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        let before = try await store.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(before, "Bearer access-old")
        clock.advance(95)
        let refreshed = try await store.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(refreshed, "Bearer access-new")
        let reopened = makeStore(vault: vault, transport: transport, clock: clock)
        let restored = try await reopened.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(restored, "Bearer access-new")
        clock.advance(95)
        let later = try await reopened.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(later, "Bearer access-later")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(parameters(requests[0]), ["client_id": "client", "grant_type": "refresh_token", "refresh_token": "refresh-old"])
        XCTAssertEqual(parameters(requests[1])["refresh_token"], "refresh-new")
    }

    func testConcurrentRejectionsRotateOnlyOnce() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock()
        let transport = OAuthRefreshTransport([#"{"access_token":"access-new","refresh_token":"refresh-new","expires_in":100}"#])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOAuth(initial(nil), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        await transport.pause()
        let ref = reference, resource = endpoint
        let first = Task { try await store.refresh(reference: ref, resourceEndpoint: resource, rejectedAuthorization: "Bearer access-old") }
        defer { first.cancel(); Task { await transport.release() } }
        try await waitForExchange(transport)
        let second = Task { try await store.refresh(reference: ref, resourceEndpoint: resource, rejectedAuthorization: "Bearer access-old") }
        await transport.release()
        let a = try await first.value, b = try await second.value, requests = await transport.requests
        XCTAssertEqual(a, "Bearer access-new"); XCTAssertEqual(b, "Bearer access-new"); XCTAssertEqual(requests.count, 1)
    }

    func testFailedRotationWriteRetriesNewTokenWithoutReusingOldRefreshToken() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock()
        let transport = OAuthRefreshTransport([#"{"access_token":"access-new","refresh_token":"refresh-new","expires_in":100}"#])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOAuth(initial(), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        clock.advance(95); await vault.failWrite()
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Vault failure must be reported") } catch {}
        let recovered = try await store.authorization(reference: reference, resourceEndpoint: endpoint), requests = await transport.requests
        XCTAssertEqual(recovered, "Bearer access-new"); XCTAssertEqual(requests.count, 1)
        let reopened = makeStore(vault: vault, transport: transport, clock: clock)
        let restored = try await reopened.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(restored, "Bearer access-new")
    }

    func testRemovalDuringRefreshCannotResurrectCredential() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock()
        let transport = OAuthRefreshTransport([#"{"access_token":"access-new","refresh_token":"refresh-new","expires_in":100}"#])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOAuth(initial(), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        clock.advance(95); await transport.pause()
        let ref = reference, resource = endpoint
        let refreshing = Task { try await store.authorization(reference: ref, resourceEndpoint: resource) }
        defer { refreshing.cancel(); Task { await transport.release() } }
        try await waitForExchange(transport)
        let removing = Task { try await store.remove(reference: ref) }
        await transport.release()
        _ = try? await refreshing.value
        try await removing.value
        let remains = await vault.contains(reference)
        XCTAssertFalse(remains)
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Removed credential must remain absent") } catch {}
    }

    func testAmbiguousWriteAndLogoutDoNotRestoreRetiredCredential() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock()
        let transport = OAuthRefreshTransport([#"{"access_token":"access-new","refresh_token":"refresh-new","expires_in":100}"#])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOAuth(initial(), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        clock.advance(95); await vault.failAfterWriting()
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Ambiguous write must fail") } catch {}
        try await store.remove(reference: reference)
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Retired credential must not return") } catch {}
        let remains = await vault.contains(reference), requests = await transport.requests
        XCTAssertFalse(remains); XCTAssertEqual(requests.count, 1)
    }

    func testUnrefreshableTokenIsUsableUntilItsActualExpiry() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock(), transport = OAuthRefreshTransport([])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        let token = MCPOAuthToken(accessToken: "access", refreshToken: nil, tokenType: "Bearer", scope: nil, expiresIn: 100)
        try await store.storeOAuth(token, tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        clock.advance(95)
        let current = try await store.authorization(reference: reference, resourceEndpoint: endpoint)
        XCTAssertEqual(current, "Bearer access")
        clock.advance(5)
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Expired token without refresh must fail") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .expired) }
    }

    func testOpaqueCredentialDoesNotRefresh() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock(), transport = OAuthRefreshTransport([])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        try await store.storeOpaque("Bearer manual", reference: reference)
        let header = try await store.authorization(reference: reference, resourceEndpoint: endpoint)
        let retry = try await store.refresh(reference: reference, resourceEndpoint: endpoint, rejectedAuthorization: header)
        XCTAssertEqual(header, "Bearer manual"); XCTAssertNil(retry)
    }

    func testOAuthAndManualCredentialsRejectDifferentOrMissingDestination() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock(), transport = OAuthRefreshTransport([])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        let foreign = URL(string: "https://other.example.test/mcp")!
        try await store.storeOAuth(initial(nil), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
        for destination in [nil, foreign] {
            do { _ = try await store.authorization(reference: reference, resourceEndpoint: destination); XCTFail("OAuth secret must stay bound to its destination") } catch {}
            do { _ = try await store.refresh(reference: reference, resourceEndpoint: destination, rejectedAuthorization: "Bearer access-old"); XCTFail("Foreign destination must not trigger refresh") } catch {}
        }
        let requests = await transport.requests
        XCTAssertTrue(requests.isEmpty)
        let manualReference = "keychain:manual"
        try await store.storeAuthorization("Bearer manual", resourceEndpoint: endpoint, reference: manualReference)
        do { _ = try await store.authorization(reference: manualReference, resourceEndpoint: foreign); XCTFail("Manual secret must stay bound to its destination") } catch {}
        do { _ = try await store.authorization(reference: manualReference); XCTFail("Manual secret requires its destination") } catch {}
        let manual = try await store.authorization(reference: manualReference, resourceEndpoint: endpoint)
        XCTAssertEqual(manual, "Bearer manual")
    }

    func testLegacyOAuthRecordWithoutDestinationRequiresSignInWithoutDeletingIt() async throws {
        let vault = OAuthTestVault(), clock = OAuthTestClock(), transport = OAuthRefreshTransport([])
        let store = makeStore(vault: vault, transport: transport, clock: clock)
        let old = #"{"version":1,"tokenEndpoint":"https://auth.example.test/token","clientID":"client","accessToken":"old","refreshToken":"refresh"}"#
        let encoded = "filicon-mcp-oauth-v1:" + Data(old.utf8).base64EncodedString()
        try await vault.write(reference, encoded)
        do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Legacy unbound OAuth credential must require sign-in") }
        catch { XCTAssertTrue(error.localizedDescription.contains("sign in again")) }
        let preserved = try await vault.read(reference), requests = await transport.requests
        XCTAssertEqual(preserved, encoded); XCTAssertTrue(requests.isEmpty)
    }

    func testMalformedExpiryAndRefreshTokenAreRejected() async throws {
        for field in [#""expires_in":-1"#, #""expires_in":true"#, #""expires_in":"3600"#,
                      #""expires_in":3155760001"#, #""refresh_token":"""#, #""refresh_token":42"#] {
            let body = "{\"access_token\":\"synthetic\",\(field)}"
            let transport = OAuthRefreshTransport([body])
            let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(), transport: transport)
            do { _ = try await flow.refresh(tokenEndpoint: endpoint, clientID: "client", refreshToken: "refresh"); XCTFail("Malformed response must fail: \(field)") }
            catch let error as MCPOAuthFlowError {
                switch error { case .provider: break; default: XCTFail("Unexpected error: \(error)") }
            }
        }
    }

    func testProviderCannotEchoSecretInErrorMessage() async throws {
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(),
                                           transport: OAuthErrorResponseTransport(error: "synthetic-refresh-secret"))
        do { _ = try await flow.refresh(tokenEndpoint: endpoint, clientID: "client", refreshToken: "synthetic-refresh-secret"); XCTFail("Provider error must fail") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .provider("provider error")) }
    }

    func testRefreshFormEscapesUnicodeAndReservedCharacters() async throws {
        let transport = OAuthRefreshTransport([#"{"access_token":"access"}"#])
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(), transport: transport)
        _ = try await flow.refresh(tokenEndpoint: endpoint, clientID: "client", refreshToken: "ré+ &")
        let requests = await transport.requests
        let body = String(decoding: try XCTUnwrap(requests.first?.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains("refresh_token=r%C3%A9%2B%20%26"))
        XCTAssertEqual(parameters(try XCTUnwrap(requests.first))["refresh_token"], "ré+ &")
    }

    func testInvalidAccessTokenCannotReplaceUsableCredential() async throws {
        for bad in ["contains space", "非ASCII", String(repeating: "a", count: 8_186)] {
            let body = try JSONSerialization.data(withJSONObject: ["access_token": bad, "refresh_token": "rotated"])
            let transport = OAuthRefreshTransport([String(decoding: body, as: UTF8.self)])
            let vault = OAuthTestVault(), clock = OAuthTestClock()
            let store = makeStore(vault: vault, transport: transport, clock: clock)
            try await store.storeOAuth(initial(), tokenEndpoint: endpoint, clientID: "client", resourceEndpoint: endpoint, reference: reference)
            let original = try await vault.read(reference)
            clock.advance(95)
            do { _ = try await store.authorization(reference: reference, resourceEndpoint: endpoint); XCTFail("Invalid access token must be rejected") } catch {}
            let raw = try await vault.read(reference)
            XCTAssertEqual(raw, original)
        }
    }
}
