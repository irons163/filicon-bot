import Foundation
import XCTest
@testable import FiliconMCP

private actor RefreshHTTPProbe: MCPHTTPDataLoading {
    let endpoint: URL
    let foreign: Bool
    private(set) var requests: [URLRequest] = []
    private(set) var refreshes = 0
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var enteredResolver = false
    init(endpoint: URL, foreign: Bool = false) { self.endpoint = endpoint; self.foreign = foreign }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        requests.append(request)
        let status = requests.count == 1 ? 401 : 200
        let url = foreign ? URL(string: "https://other.example.test/mcp")! : endpoint
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return .init(data: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8), response: response)
    }
    func refresh(_ reference: String, _ rejected: String) -> String? {
        refreshes += 1
        return rejected == "Bearer old" ? "Bearer new" : nil
    }
    func pausedResolve() async -> String {
        enteredResolver = true
        await withCheckedContinuation { gate = $0 }
        return "Bearer old"
    }
    func release() { gate?.resume(); gate = nil }
}

private actor HTTPRefreshVault {
    private var value = ""
    func read() -> String { value }
    func write(_ value: String) { self.value = value }
    func remove() { value = "" }
}

private actor HTTPRefreshTokenExchange: MCPOAuthTokenTransport {
    private(set) var count = 0
    func exchange(request: URLRequest, expectedEndpoint: URL) async throws -> MCPOAuthHTTPResponse {
        count += 1
        return .init(statusCode: 200, finalURL: expectedEndpoint,
                     body: Data(#"{"access_token":"new","refresh_token":"rotated","expires_in":3600}"#.utf8))
    }
}

private struct SameOriginChangedPathLoader: MCPHTTPDataLoading {
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let response = HTTPURLResponse(url: URL(string: "https://mcp.example.test/other")!, statusCode: 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return .init(data: Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8), response: response)
    }
}

private final class MCPRedirectProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var destinations = 0
    func reset() { lock.lock(); destinations = 0; lock.unlock() }
    func hit() { lock.lock(); destinations += 1; lock.unlock() }
    func count() -> Int { lock.lock(); defer { lock.unlock() }; return destinations }
}

private final class MCPRedirectProtocol: URLProtocol, @unchecked Sendable {
    static let probe = MCPRedirectProbe()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/mcp" {
            let target = URL(string: "https://mcp.example.test/other")!
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
            var redirected = request; redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        } else {
            Self.probe.hit()
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

final class MCPHTTPRefreshTests: XCTestCase {
    private let endpoint = URL(string: "https://mcp.example.test/mcp")!
    func testCaseVariantAuthorizationReferencesAreRejected() throws {
        let headers = ["Authorization": "keychain:one", "authorization": "keychain:two"]
        XCTAssertThrowsError(try MCPHTTPTransport(endpoint: endpoint, headerReferences: headers))
        XCTAssertThrowsError(try MCPServerConfig(identifier: "mail", displayName: "Mail", transport: .streamableHTTP(url: endpoint, headerReferences: headers)))
    }
    func testReadRequestRefreshesOnceAfter401() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in "Bearer old" }, loader: probe,
            authorizationRefresher: { await probe.refresh($0, $2) })
        _ = try await transport.request(.init(id: 1, method: "tools/list"))
        let requests = await probe.requests, refreshes = await probe.refreshes
        XCTAssertEqual(requests.count, 2); XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer old")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer new")
    }

    func testCompletionRefreshesOnceWithoutChangingRequestBody() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in "Bearer old" }, loader: probe,
            authorizationRefresher: { await probe.refresh($0, $2) })
        let params: MCPJSONValue = .object(["ref": .object(["type": .string("ref/prompt"), "name": .string("review")]),
            "argument": .object(["name": .string("language"), "value": .string("py")])])
        _ = try await transport.request(.init(id: 1, method: "completion/complete", params: params))
        let requests = await probe.requests, refreshes = await probe.refreshes
        XCTAssertEqual(requests.count, 2); XCTAssertEqual(refreshes, 1)
        guard requests.count == 2 else { return }
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer new")
        XCTAssertEqual(requests[0].httpBody, requests[1].httpBody)
        await transport.close()
    }

    func testResourceTemplateListRefreshesOnceAfter401() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in "Bearer old" }, loader: probe,
            authorizationRefresher: { await probe.refresh($0, $2) })
        _ = try await transport.request(.init(id: 1, method: "resources/templates/list"))
        let requests = await probe.requests, refreshes = await probe.refreshes
        XCTAssertEqual(requests.count, 2); XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
        await transport.close()
    }

    func testReadRequestUsesPersistedRotatedCredential() async throws {
        let vault = HTTPRefreshVault(), exchange = HTTPRefreshTokenExchange(), probe = RefreshHTTPProbe(endpoint: endpoint)
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(), transport: exchange)
        let store = MCPOAuthCredentialStore(read: { _ in await vault.read() }, write: { _, value in await vault.write(value) },
                                            remove: { _ in await vault.remove() }, flow: flow)
        let token = MCPOAuthToken(accessToken: "old", refreshToken: "refresh-old", tokenType: "Bearer", scope: nil, expiresIn: nil)
        try await store.storeOAuth(token, tokenEndpoint: URL(string: "https://auth.example.test/token")!, clientID: "client", resourceEndpoint: endpoint, reference: "keychain:test")
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { try await store.authorization(reference: $0) }, loader: probe,
            authorizationResolver: { try await store.authorization(reference: $0, resourceEndpoint: $1) },
            authorizationRefresher: { try await store.refresh(reference: $0, resourceEndpoint: $1, rejectedAuthorization: $2) })
        _ = try await transport.request(.init(id: 1, method: "tools/list"))
        let requests = await probe.requests, count = await exchange.count
        let current = try await store.authorization(reference: "keychain:test", resourceEndpoint: endpoint)
        XCTAssertEqual(requests.count, 2); XCTAssertEqual(count, 1)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer new")
        XCTAssertEqual(current, "Bearer new")
    }

    func testChangedEndpointNeverReceivesBoundCredential() async throws {
        let vault = HTTPRefreshVault(), exchange = HTTPRefreshTokenExchange()
        let foreign = URL(string: "https://other.example.test/mcp")!, probe = RefreshHTTPProbe(endpoint: foreign)
        let flow = MCPOAuthFlowCoordinator(pendingCoordinator: MCPOAuthPendingCoordinator(), transport: exchange)
        let store = MCPOAuthCredentialStore(read: { _ in await vault.read() }, write: { _, value in await vault.write(value) },
                                            remove: { _ in await vault.remove() }, flow: flow)
        let token = MCPOAuthToken(accessToken: "old", refreshToken: "refresh-old", tokenType: "Bearer", scope: nil, expiresIn: nil)
        try await store.storeOAuth(token, tokenEndpoint: URL(string: "https://auth.example.test/token")!, clientID: "client", resourceEndpoint: endpoint, reference: "keychain:test")
        let transport = try MCPHTTPTransport(endpoint: foreign, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { try await store.authorization(reference: $0) }, loader: probe,
            authorizationResolver: { try await store.authorization(reference: $0, resourceEndpoint: $1) },
            authorizationRefresher: { try await store.refresh(reference: $0, resourceEndpoint: $1, rejectedAuthorization: $2) })
        do { _ = try await transport.request(.init(id: 1, method: "tools/list")); XCTFail("Credential must not reach a different endpoint") } catch {}
        let requests = await probe.requests, count = await exchange.count
        XCTAssertTrue(requests.isEmpty); XCTAssertEqual(count, 0)
    }

    func testToolCallIsNeverAutomaticallyReplayed() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in "Bearer old" }, loader: probe,
            authorizationRefresher: { await probe.refresh($0, $2) })
        do { _ = try await transport.request(.init(id: 1, method: "tools/call")); XCTFail("A rejected tool call must not be replayed") }
        catch { XCTAssertTrue(error.localizedDescription.contains("remote outcome")) }
        let requests = await probe.requests, refreshes = await probe.refreshes
        XCTAssertEqual(requests.count, 1); XCTAssertEqual(refreshes, 1)
    }

    func testForeignResponseCannotTriggerRefresh() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint, foreign: true)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in "Bearer old" }, loader: probe,
            authorizationRefresher: { await probe.refresh($0, $2) })
        do { _ = try await transport.request(.init(id: 1, method: "tools/list")); XCTFail("Foreign response must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
        let refreshes = await probe.refreshes
        XCTAssertEqual(refreshes, 0)
    }

    func testCredentialedResponseFromDifferentPathIsRejected() async throws {
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
                                             secretResolver: { _ in "Bearer fixture" }, loader: SameOriginChangedPathLoader())
        do { _ = try await transport.request(.init(id: 1, method: "tools/list")); XCTFail("Different resource path must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
    }

    func testSecureLoaderStopsRedirectBeforeCredentialLeavesOriginalPath() async throws {
        MCPRedirectProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPRedirectProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        var request = URLRequest(url: endpoint, timeoutInterval: 3); request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        do { _ = try await loader.load(request); XCTFail("Credentialed redirect must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
        XCTAssertEqual(MCPRedirectProtocol.probe.count(), 0)
    }

    func testServerReplyNeverFollowsRedirectEvenWithoutAuthorizationHeader() async throws {
        MCPRedirectProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPRedirectProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: true)
        var request = URLRequest(url: endpoint, timeoutInterval: 3)
        request.httpMethod = "POST"
        request.httpBody = Data(#"{"jsonrpc":"2.0","id":"fixture","result":{"action":"accept"}}"#.utf8)
        do { _ = try await loader.loadServerReply(request); XCTFail("Form responses must not be redirected") }
        catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
        XCTAssertEqual(MCPRedirectProtocol.probe.count(), 0)
    }

    func testCloseWhileResolvingDoesNotSendRequest() async throws {
        let probe = RefreshHTTPProbe(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:test"],
            secretResolver: { _ in await probe.pausedResolve() }, loader: probe)
        let request = Task { try await transport.request(.init(id: 1, method: "tools/list")) }
        defer { request.cancel(); Task { await probe.release() } }
        for _ in 0..<500 where !(await probe.enteredResolver) { try await Task.sleep(for: .milliseconds(10)) }
        guard await probe.enteredResolver else { return XCTFail("Resolver did not pause") }
        await transport.close()
        await probe.release()
        do { _ = try await request.value; XCTFail("Closed transport must not send") } catch {}
        let requests = await probe.requests
        XCTAssertTrue(requests.isEmpty)
    }
}
