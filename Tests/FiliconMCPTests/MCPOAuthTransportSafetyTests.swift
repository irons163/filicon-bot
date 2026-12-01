import Foundation
import XCTest
@testable import FiliconMCP

private final class OAuthNetworkProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var startsValue = 0, chunksValue = 0, stopsValue = 0, foreignValue = 0
    func reset() { lock.lock(); startsValue = 0; chunksValue = 0; stopsValue = 0; foreignValue = 0; lock.unlock() }
    func start(foreign: Bool) { lock.lock(); startsValue += 1; if foreign { foreignValue += 1 }; lock.unlock() }
    func chunk() { lock.lock(); chunksValue += 1; lock.unlock() }
    func stop() { lock.lock(); stopsValue += 1; lock.unlock() }
    func counts() -> (starts: Int, chunks: Int, stops: Int, foreign: Int) {
        lock.lock(); defer { lock.unlock() }; return (startsValue, chunksValue, stopsValue, foreignValue)
    }
}

private final class OAuthNetworkProtocol: URLProtocol, @unchecked Sendable {
    static let probe = OAuthNetworkProbe()
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.probe.start(foreign: url.host == "foreign.test")
        if url.path == "/redirect" {
            let destination = URL(string: "https://foreign.test/token")!
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": destination.absoluteString])!
            var redirected = request; redirected.url = destination
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response); return
        }
        let oversized = url.path == "/declared" || url.path == "/stream"
        let headers = url.path == "/declared" ? ["Content-Length": "5000000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/error" ? 400 : 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/stall" { return }
        if url.path == "/exact" || url.path == "/over" {
            let count = URLSessionMCPOAuthTokenTransport.maximumResponseBytes + (url.path == "/over" ? 1 : 0)
            client?.urlProtocol(self, didLoad: Data(repeating: 0x41, count: count)); client?.urlProtocolDidFinishLoading(self); return
        }
        if !oversized {
            let json = url.path == "/error" ? #"{"error":"invalid_grant"}"# : #"{"access_token":"fixture-token"}"#
            client?.urlProtocol(self, didLoad: Data(json.utf8)); client?.urlProtocolDidFinishLoading(self); return
        }
        DispatchQueue.global().async { [self] in
            let bytes = Data(repeating: 0x20, count: 16 * 1_024)
            for _ in 0..<100 {
                lock.lock(); let shouldStop = stopped; lock.unlock()
                if shouldStop { return }
                Self.probe.chunk(); client?.urlProtocol(self, didLoad: bytes)
                Thread.sleep(forTimeInterval: 0.003)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock(); Self.probe.stop() }
}

private final class PermissiveOAuthSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request)
    }
}

final class MCPOAuthTransportSafetyTests: XCTestCase {
    private func transport() -> URLSessionMCPOAuthTokenTransport {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthNetworkProtocol.self]
        return URLSessionMCPOAuthTokenTransport(session: URLSession(configuration: config))
    }
    private func request(_ address: String) -> URLRequest {
        var request = URLRequest(url: URL(string: address)!, timeoutInterval: 1)
        request.httpMethod = "POST"; request.httpBody = Data("code=fixture".utf8)
        return request
    }

    func testOversizedTokenResponseStopsBeforeEntireBody() async throws {
        for path in ["declared", "stream"] {
            OAuthNetworkProtocol.probe.reset()
            let url = URL(string: "https://oauth.test/\(path)")!
            do { _ = try await transport().exchange(request: request(url.absoluteString), expectedEndpoint: url); XCTFail("Oversized token response must fail") }
            catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .responseTooLarge) }
            try await Task.sleep(for: .milliseconds(50))
            let counts = OAuthNetworkProtocol.probe.counts()
            XCTAssertLessThan(counts.chunks, path == "declared" ? 10 : 95)
        }
    }

    func testMismatchedOrInsecureEndpointIsRejectedBeforeSendingCode() async throws {
        for (source, expected) in [("https://foreign.test/token", "https://oauth.test/token"),
                                   ("http://oauth.test/token", "http://oauth.test/token"),
                                   ("https://oauth.test/token?code=other", "https://oauth.test/token?code=other"),
                                   ("https://oauth.test/token?tenant=one", "https://oauth.test/token?tenant=two")] {
            OAuthNetworkProtocol.probe.reset()
            do { _ = try await transport().exchange(request: request(source), expectedEndpoint: URL(string: expected)!); XCTFail("Unsafe endpoint must fail") }
            catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .insecureRedirect) }
            XCTAssertEqual(OAuthNetworkProtocol.probe.counts().starts, 0)
        }
        OAuthNetworkProtocol.probe.reset()
        let url = URL(string: "https://oauth.test/token")!
        do { _ = try await transport().exchange(request: URLRequest(url: url), expectedEndpoint: url); XCTFail("Non-POST must fail") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .insecureRedirect) }
        XCTAssertEqual(OAuthNetworkProtocol.probe.counts().starts, 0)
    }

    func testRedirectNeverSendsAuthorizationCodeToAnotherOrigin() async throws {
        OAuthNetworkProtocol.probe.reset()
        let url = URL(string: "https://oauth.test/redirect")!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthNetworkProtocol.self]
        let session = URLSession(configuration: config, delegate: PermissiveOAuthSessionDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let transport = URLSessionMCPOAuthTokenTransport(session: session)
        do { _ = try await transport.exchange(request: request(url.absoluteString), expectedEndpoint: url); XCTFail("Redirect must fail") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .insecureRedirect) }
        XCTAssertEqual(OAuthNetworkProtocol.probe.counts().foreign, 0)
    }

    func testCancellingTokenExchangeIsNotReportedAsNetworkFailure() async throws {
        OAuthNetworkProtocol.probe.reset()
        let url = URL(string: "https://oauth.test/stall")!, tokenTransport = transport(), tokenRequest = request("https://oauth.test/stall")
        let task = Task { try await tokenTransport.exchange(request: tokenRequest, expectedEndpoint: url) }
        defer { task.cancel() }
        for _ in 0..<500 where OAuthNetworkProtocol.probe.counts().starts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        guard OAuthNetworkProtocol.probe.counts().starts > 0 else { return XCTFail("Token exchange did not start") }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must stop token exchange") }
        catch is CancellationError {}
        for _ in 0..<500 where OAuthNetworkProtocol.probe.counts().stops == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(OAuthNetworkProtocol.probe.counts().stops, 1)
    }

    func testTokenResponseBoundaryAndProviderErrorArePreserved() async throws {
        let normal = URL(string: "https://oauth.test/token?tenant=example")!
        let success = try await transport().exchange(request: request(normal.absoluteString), expectedEndpoint: normal)
        XCTAssertEqual(success.body, Data(#"{"access_token":"fixture-token"}"#.utf8))
        let exact = URL(string: "https://oauth.test/exact")!
        let accepted = try await transport().exchange(request: request(exact.absoluteString), expectedEndpoint: exact)
        XCTAssertEqual(accepted.body.count, URLSessionMCPOAuthTokenTransport.maximumResponseBytes)
        let oversized = URL(string: "https://oauth.test/over")!
        do { _ = try await transport().exchange(request: request(oversized.absoluteString), expectedEndpoint: oversized); XCTFail("One byte above the limit must fail") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .responseTooLarge) }
        let errorURL = URL(string: "https://oauth.test/error")!
        let providerError = try await transport().exchange(request: request(errorURL.absoluteString), expectedEndpoint: errorURL)
        XCTAssertEqual(providerError.statusCode, 400)
        XCTAssertEqual(providerError.body, Data(#"{"error":"invalid_grant"}"#.utf8))
    }

    func testAbsoluteDeadlineCancelsStalledTokenExchange() async throws {
        OAuthNetworkProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OAuthNetworkProtocol.self]
        let transport = URLSessionMCPOAuthTokenTransport(session: URLSession(configuration: configuration), resourceTimeout: 5)
        let endpoint = URL(string: "https://oauth.test/stall")!
        var tokenRequest = request(endpoint.absoluteString)
        tokenRequest.timeoutInterval = 20
        let task = Task { try await transport.exchange(request: tokenRequest, expectedEndpoint: endpoint) }
        defer { task.cancel() }
        for _ in 0..<500 where OAuthNetworkProtocol.probe.counts().starts == 0 { try await Task.sleep(for: .milliseconds(10)) }
        guard OAuthNetworkProtocol.probe.counts().starts > 0 else { return XCTFail("Stalled exchange did not start") }
        do { _ = try await task.value; XCTFail("Stalled exchange must time out") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .transport) }
        for _ in 0..<500 where OAuthNetworkProtocol.probe.counts().stops == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(OAuthNetworkProtocol.probe.counts().stops, 1)
    }

    func testCompletionRejectsChangedOAuthConfigurationBeforeExchange() async throws {
        let pending = MCPOAuthPendingCoordinator(), transport = RecordingOAuthTransport()
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: pending, transport: transport)
        let original = try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: URL(string: "https://oauth.test/authorize")!, tokenEndpoint: URL(string: "https://oauth.test/token")!)
        let altered = try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: original.authorizationEndpoint, tokenEndpoint: URL(string: "https://foreign.test/token")!)
        let callback = URL(string: "http://127.0.0.1:45678/callback")!
        let prepared = try await flow.begin(serverID: "server", accountKey: "account", configuration: original, callbackURL: callback)
        let responseURL = URL(string: "\(callback)?code=fixture&state=\(prepared.pending.state)")!
        do { _ = try await flow.complete(callbackURL: responseURL, request: prepared, configuration: altered); XCTFail("Changed endpoint must fail") }
        catch {}
        let calls = await transport.calls
        XCTAssertEqual(calls, 0)
        do {
            let token = try await flow.complete(callbackURL: responseURL, request: prepared, configuration: original)
            XCTAssertEqual(token.accessToken, "fixture-token")
        } catch { XCTFail("The original configuration should remain usable: \(error)") }
    }

    func testCoordinatorRejectsUntrustedTransportEndpointAndRedirectResponse() async throws {
        for outcome in ["foreign", "query", "redirect"] {
            let pending = MCPOAuthPendingCoordinator(), transport = MisboundOAuthTransport(outcome: outcome)
            let flow = MCPOAuthFlowCoordinator(pendingCoordinator: pending, transport: transport)
            let configuration = try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: URL(string: "https://oauth.test/authorize")!, tokenEndpoint: URL(string: "https://oauth.test/token")!)
            let callback = URL(string: "http://127.0.0.1:45678/callback")!
            let prepared = try await flow.begin(serverID: "server", accountKey: "account", configuration: configuration, callbackURL: callback)
            let responseURL = URL(string: "\(callback)?code=fixture&state=\(prepared.pending.state)")!
            do { _ = try await flow.complete(callbackURL: responseURL, request: prepared, configuration: configuration); XCTFail("Unexpected transport endpoint must fail") }
            catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .insecureRedirect) }
        }
    }

    func testOAuthEndpointsRejectInjectedProtocolParameters() throws {
        let authorization = URL(string: "https://oauth.test/authorize")!, token = URL(string: "https://oauth.test/token")!
        for query in ["%73tate=attacker", "redirect_uri%00=https%3A%2F%2Fforeign.test", "login_hint=person%0aother", "redirect_uri=https%3A%2F%2Fforeign.test", "code_challenge=wrong", "client_id=wrong", "scope=other"] {
            let url = URL(string: "https://oauth.test/authorize?\(query)")!
            XCTAssertThrowsError(try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: url, tokenEndpoint: token))
        }
        for query in ["code=attacker", "code_verifier=wrong", "grant_type=refresh_token", "client_secret=secret"] {
            let url = URL(string: "https://oauth.test/token?\(query)")!
            XCTAssertThrowsError(try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: authorization, tokenEndpoint: url))
        }
        XCTAssertNoThrow(try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: URL(string: "https://oauth.test/authorize?login_hint=person%40example.test&prompt=consent")!, tokenEndpoint: token))
    }

    func testCancelledOrSupersededAttemptCannotReturnLateToken() async throws {
        for (mode, outcome) in ["cancel", "cancel-all", "new-attempt", "task"].flatMap({ mode in ["success", "denied", "transport"].map { (mode, $0) } }) {
            let pending = MCPOAuthPendingCoordinator(), transport = PausedOAuthTransport(outcome: outcome)
            let flow = MCPOAuthFlowCoordinator(pendingCoordinator: pending, transport: transport)
            let configuration = try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: URL(string: "https://oauth.test/authorize")!, tokenEndpoint: URL(string: "https://oauth.test/token")!)
            let callback = URL(string: "http://127.0.0.1:45678/callback")!
            let prepared = try await flow.begin(serverID: "server", accountKey: "account", configuration: configuration, callbackURL: callback)
            let responseURL = URL(string: "\(callback)?code=fixture&state=\(prepared.pending.state)")!
            let completing = Task { try await flow.complete(callbackURL: responseURL, request: prepared, configuration: configuration) }
            for _ in 0..<500 where !(await transport.entered) { try await Task.sleep(for: .milliseconds(10)) }
            guard await transport.entered else { await transport.release(); completing.cancel(); return XCTFail("Exchange did not start") }
            switch mode {
            case "cancel": await pending.cancel(serverID: "server", accountKey: "account")
            case "cancel-all": await pending.cancelAll()
            case "task": completing.cancel()
            default: _ = try await flow.begin(serverID: "server", accountKey: "account", configuration: configuration, callbackURL: callback)
            }
            await transport.release()
            do { _ = try await completing.value; XCTFail("Late \(outcome) must not be returned after \(mode)") }
            catch is CancellationError { XCTAssertEqual(mode, "task") }
            catch let error as MCPOAuthError { XCTAssertNotEqual(mode, "task"); XCTAssertEqual(error, .superseded) }
        }
    }

    func testTokenResponseAfterAuthorizationDeadlineIsRejected() async throws {
        let clock = OAuthSafetyClock(), pending = MCPOAuthPendingCoordinator(), transport = PausedOAuthTransport(outcome: "success")
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: pending, transport: transport, now: { clock.now() })
        let configuration = try MCPOAuthConfiguration(clientID: "client", authorizationEndpoint: URL(string: "https://oauth.test/authorize")!, tokenEndpoint: URL(string: "https://oauth.test/token")!)
        let callback = URL(string: "http://127.0.0.1:45678/callback")!
        let prepared = try await flow.begin(serverID: "server", accountKey: "account", configuration: configuration, callbackURL: callback, lifetime: 1)
        let responseURL = URL(string: "\(callback)?code=fixture&state=\(prepared.pending.state)")!
        let task = Task { try await flow.complete(callbackURL: responseURL, request: prepared, configuration: configuration) }
        for _ in 0..<500 where !(await transport.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await transport.entered else { await transport.release(); task.cancel(); return XCTFail("Exchange did not start") }
        clock.advance(); await transport.release()
        do { _ = try await task.value; XCTFail("Expired authorization must not return a token") }
        catch let error as MCPOAuthFlowError { XCTAssertEqual(error, .expired) }
    }
}

private actor RecordingOAuthTransport: MCPOAuthTokenTransport {
    private(set) var calls = 0
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        calls += 1
        return .init(statusCode: 200, finalURL: expectedEndpoint, body: Data(#"{"access_token":"fixture-token"}"#.utf8))
    }
}

private struct MisboundOAuthTransport: MCPOAuthTokenTransport {
    let outcome: String
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        let url = outcome == "foreign" ? URL(string: "https://foreign.test/token")!
            : outcome == "query" ? URL(string: "https://oauth.test/token?extra=1")! : expectedEndpoint
        return .init(statusCode: outcome == "redirect" ? 302 : 200, finalURL: url,
                     body: Data(#"{"access_token":"fixture-token"}"#.utf8))
    }
}

private actor PausedOAuthTransport: MCPOAuthTokenTransport {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private let outcome: String
    init(outcome: String) { self.outcome = outcome }
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        entered = true
        await withCheckedContinuation { continuation = $0 }
        if outcome == "transport" { throw MCPOAuthFlowError.transport }
        if outcome == "denied" { return .init(statusCode: 400, finalURL: expectedEndpoint, body: Data(#"{"error":"access_denied"}"#.utf8)) }
        return .init(statusCode: 200, finalURL: expectedEndpoint, body: Data(#"{"access_token":"fixture-token"}"#.utf8))
    }
    func release() { continuation?.resume(); continuation = nil }
}

private final class OAuthSafetyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance() { lock.lock(); value = value.addingTimeInterval(2); lock.unlock() }
}
