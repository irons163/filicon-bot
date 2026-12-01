import Foundation
import XCTest
@testable import FiliconMCP

private actor PingHold {
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor PingSequence {
    private(set) var ids: [MCPServerRequestID] = []
    func append(_ id: MCPServerRequestID) { ids.append(id) }
}

private actor PingRefresh {
    private(set) var attempts = 0
    let gate: PingHold?
    init(gate: PingHold? = nil) { self.gate = gate }
    func refresh(_ rejected: String) async -> String? {
        attempts += 1
        if let gate { await gate.wait() }
        return rejected == "Bearer old" ? "Bearer new" : nil
    }
}

private actor PingHTTPFixture: MCPHTTPStandaloneEventLoading {
    enum Scenario: Equatable { case standalone, request, parallel, multiple, invalidParams, formOnly }
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let scenario: Scenario
    let hold = PingHold()
    let replyHold = PingHold()
    let holdReply: Bool
    let rejectOldReply: Bool
    let rejectAllReplies: Bool
    let foreignUnauthorized: Bool
    private(set) var replies: [URLRequest] = []
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var cancelled = false
    private var ping: String {
        scenario == .invalidParams ? #"{"jsonrpc":"2.0","id":"server-ping","method":"ping","params":[]}"# :
            #"{"jsonrpc":"2.0","id":"server-ping","method":"ping"}"#
    }
    private let form = #"{"jsonrpc":"2.0","id":"form","method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}"#
    private let form2 = #"{"jsonrpc":"2.0","id":"form-2","method":"elicitation/create","params":{"message":"Confirm again","requestedSchema":{"type":"object","properties":{}}}}"#
    init(_ scenario: Scenario, holdReply: Bool = false, rejectOldReply: Bool = false,
         rejectAllReplies: Bool = false, foreignUnauthorized: Bool = false) {
        self.scenario = scenario; self.holdReply = holdReply; self.rejectOldReply = rejectOldReply
        self.rejectAllReplies = rejectAllReplies; self.foreignUnauthorized = foreignUnauthorized
    }

    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try handle(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        guard request.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" else { return try handle(request) }
        if scenario == .parallel || scenario == .multiple || scenario == .formOnly { try onEvent(Data(form.utf8)) }
        if scenario == .multiple { try onEvent(Data(form2.utf8)) }
        if scenario != .formOnly { try onEvent(Data(ping.utf8)) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled { continuation.resume(throwing: CancellationError()) } else { waiter = continuation }
            }
        } onCancel: { Task { await self.cancel() } }
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        if let onEvent { return try await load(request, onEvent: onEvent) }
        return try handle(request)
    }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        if serverReply { return try await loadServerReply(request, authority: authority ?? .init()) }
        return try await loadGuarded(request, authority: authority ?? .init(), onEvent: onEvent)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        if holdReply { await replyHold.wait() }
        try authority.commit { replies.append(request) }
        if rejectAllReplies || (rejectOldReply && request.value(forHTTPHeaderField: "Authorization") == "Bearer old") {
            let url = foreignUnauthorized ? URL(string: "https://other.example/mcp")! : endpoint
            return .init(data: Data(), response: HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        if scenario == .request || scenario == .invalidParams || scenario == .formOnly ||
            (scenario == .parallel && replies.count == 2) || (scenario == .multiple && replies.count == 3) {
            let prefix = scenario == .multiple ? "data: \(form)\n\ndata: \(form2)\n\n" :
                ((scenario == .parallel || scenario == .formOnly) ? "data: \(form)\n\n" : "")
            let pingEvent = scenario == .formOnly ? "" : "data: \(ping)\n\n"
            let stream = prefix + pingEvent + "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[]}}\n\n"
            waiter?.resume(returning: response(status: 200, headers: ["Content-Type": "text/event-stream"], body: stream))
            waiter = nil
        }
        return response(status: 202, headers: [:], body: "")
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try authority.commit {}
        if scenario == .standalone { try onEvent(Data(ping.utf8), "ping-event") }
        await hold.wait()
        return response(status: 200, headers: ["Content-Type": "text/event-stream"], body: "")
    }
    private func handle(_ request: URLRequest) throws -> MCPHTTPResponse {
        let method = request.value(forHTTPHeaderField: "Mcp-Method")
        if method == "notifications/initialized" { return response(status: 202, headers: [:], body: "") }
        if method == "initialize" {
            let object = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let id = object?["id"] as? Int ?? 1
            return response(status: 200, headers: ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"],
                            body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}")
        }
        throw MCPError.unavailable("Unexpected fixture request")
    }
    private func response(status: Int, headers: [String: String], body: String) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
    private func cancel() { cancelled = true; waiter?.resume(throwing: CancellationError()); waiter = nil }
}

private final class PingURLProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var saved: [(URLRequest, Data?)] = []
    private var original: PingURLProtocol?
    func reset() { lock.lock(); defer { lock.unlock() }; saved.removeAll(); original = nil }
    func attach(_ value: PingURLProtocol) { lock.lock(); defer { lock.unlock() }; original = value }
    func append(_ request: URLRequest, body: Data?) -> PingURLProtocol? {
        lock.lock(); defer { lock.unlock() }; saved.append((request, body))
        let expected = original?.request.url?.path == "/initialize-ping" ? 1 : 2
        guard saved.count == expected else { return nil }
        let result = original; original = nil; return result
    }
    func replies() -> [(URLRequest, Data?)] { lock.lock(); defer { lock.unlock() }; return saved }
}

private actor InitializationHeadersFixture: MCPHTTPInitializationEventLoading {
    enum Scenario: Equatable { case missing, foreign, invalidSession, unauthorized, mismatch, repeated }
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let scenario: Scenario
    private(set) var replies = 0
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var cancelled = false
    private let ping = #"{"jsonrpc":"2.0","id":"init-ping","method":"ping"}"#
    init(_ scenario: Scenario) { self.scenario = scenario }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { throw MCPError.unavailable("Unexpected loader") }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        throw MCPError.unavailable("Expected initialization headers")
    }
    func loadInitialization(_ request: URLRequest, authority: MCPReplyAuthority,
                            onEvent: @escaping @Sendable (Data) throws -> Void,
                            onResponseHeaders: @escaping @Sendable (HTTPURLResponse) -> Void) async throws -> MCPHTTPResponse {
        try authority.commit {}
        if scenario != .missing {
            let url = scenario == .foreign ? URL(string: "https://other.example/mcp")! : endpoint
            let session = scenario == .invalidSession ? "invalid session" : "first-session"
            let status = scenario == .unauthorized ? 401 : 200
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream", "MCP-Session-Id": session])!
            onResponseHeaders(response)
            if scenario == .repeated { onResponseHeaders(response) }
        }
        try onEvent(Data(ping.utf8))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled { continuation.resume(throwing: CancellationError()) } else { waiter = continuation }
            }
        } onCancel: { Task { await self.cancel() } }
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit { replies += 1 }
        let stream = "data: \(ping)\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\"}}\n\n"
        let final = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream", "MCP-Session-Id": "second-session"])!
        waiter?.resume(returning: .init(data: Data(stream.utf8), response: final)); waiter = nil
        return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: nil, headerFields: nil)!)
    }
    private func cancel() { cancelled = true; waiter?.resume(throwing: CancellationError()); waiter = nil }
}

private final class PingURLProtocol: URLProtocol, @unchecked Sendable {
    static let probe = PingURLProbe()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if request.httpMethod == "GET" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("id: cursor-ping\ndata: {\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"ping\"}\n\n".utf8))
            return
        }
        if url.path == "/parallel" && request.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" {
            Self.probe.attach(self)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let form = #"data: {"jsonrpc":"2.0","id":"form","method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}"#
            let ping = #"data: {"jsonrpc":"2.0","id":"ping","method":"ping"}"#
            client?.urlProtocol(self, didLoad: Data((form + "\n\n" + ping + "\n\n").utf8))
            return
        }
        if url.path == "/initialize-ping" && request.value(forHTTPHeaderField: "Mcp-Method") == "initialize" {
            Self.probe.attach(self)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream", "MCP-Session-Id": "fixture-session"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("data: {\"jsonrpc\":\"2.0\",\"id\":\"init-ping\",\"method\":\"ping\"}\n\n".utf8))
            return
        }
        let initialize = request.value(forHTTPHeaderField: "Mcp-Method") == "initialize"
        let original = request.value(forHTTPHeaderField: "Mcp-Method") == nil ? Self.probe.append(request, body: Self.body(request)) : nil
        let accepted = url.path != "/initialize-ping" || request.value(forHTTPHeaderField: "Mcp-Method") != nil ||
            (request.value(forHTTPHeaderField: "MCP-Session-Id") == "fixture-session" && request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-11-25")
        let headers = initialize ? ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: initialize ? 200 : (accepted ? 202 : 400), httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if initialize { client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
        if let original {
            let final = url.path == "/initialize-ping" ?
                "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-11-25\"}}\n\n" :
                "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"content\":[]}}\n\n"
            original.client?.urlProtocol(original, didLoad: Data(final.utf8))
            original.client?.urlProtocolDidFinishLoading(original)
        }
    }
    override func stopLoading() {}
    private static func body(_ request: URLRequest) -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&bytes, maxLength: bytes.count)
            guard count >= 0 else { return nil }
            if count == 0 { return result }
            result.append(contentsOf: bytes.prefix(count))
        }
    }
}

final class MCPServerPingTests: XCTestCase {
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw MCPError.timeout
    }

    func testLegacyStdioRespondsDuringInitializeAndWhenIdleWithoutFormCapability() async throws {
        let script = """
        import json,sys
        idle_done=False; pending_list=None
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize':
                for ping_id in [0,r['id']]:
                    print(json.dumps({'jsonrpc':'2.0','id':ping_id,'method':'ping'}),flush=True)
                    p=json.loads(sys.stdin.readline())
                    if p.get('id')!=ping_id or p.get('result')!={}: sys.exit(7)
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='notifications/initialized':
                print(json.dumps({'jsonrpc':'2.0','id':'idle','method':'ping'}),flush=True)
                continue
            elif r.get('id')=='idle' and 'result' in r:
                if r.get('result')!={}: sys.exit(8)
                idle_done=True
                if pending_list is not None:
                    print(json.dumps({'jsonrpc':'2.0','id':pending_list,'result':{'tools':[{'name':'alive','inputSchema':{'type':'object'}}]}}),flush=True)
                continue
            elif m=='tools/list':
                if not idle_done: pending_list=r['id']; continue
                out={'result':{'tools':[{'name':'alive','inputSchema':{'type':'object'}}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["alive"])
    }

    func testHTTPStandalonePingReturnsEmptyResult() async throws {
        let fixture = PingHTTPFixture(.standalone)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.replies.count == 1 }
        let requests = await fixture.replies, reply = try XCTUnwrap(requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, "server-ping")
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Session-Id"), "fixture-session")
    }

    func testDefaultHTTPEventLoaderRespondsToStandalonePing() async throws {
        PingURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PingURLProtocol.self]
        let endpoint = URL(string: "https://fixture.example/mcp")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: MCPSecureURLSessionLoader(configuration: configuration))
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { !PingURLProtocol.probe.replies().isEmpty }
        let (reply, data) = try XCTUnwrap(PingURLProtocol.probe.replies().first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
        XCTAssertEqual(body["id"] as? Int, 0)
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Session-Id"), "fixture-session")
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
        XCTAssertNil(reply.value(forHTTPHeaderField: "Last-Event-ID"))
    }

    func testHTTPInitializePingUsesSessionFromResponseHeaders() async throws {
        PingURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PingURLProtocol.self]
        let endpoint = URL(string: "https://fixture.example/initialize-ping")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: MCPSecureURLSessionLoader(configuration: configuration))
        defer { Task { await transport.close() } }
        let response = try await transport.request(.init(id: 1, method: "initialize"), timeout: .seconds(3))
        XCTAssertEqual(response.result?.objectValue?["protocolVersion"], .string("2025-11-25"))
        let (reply, data) = try XCTUnwrap(PingURLProtocol.probe.replies().first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, "init-ping")
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Session-Id"), "fixture-session")
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
    }

    func testInitializationPingRejectsMissingUntrustedOrChangedHeaders() async throws {
        for scenario in [InitializationHeadersFixture.Scenario.missing, .foreign, .invalidSession, .unauthorized, .mismatch, .repeated] {
            let fixture = InitializationHeadersFixture(scenario)
            let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
            do {
                _ = try await transport.request(.init(id: 1, method: "initialize"), timeout: .seconds(3))
                XCTFail("Invalid initialization headers must fail: \(scenario)")
            } catch {
                switch scenario {
                case .missing: guard case MCPError.capabilityUnavailable = error else { XCTFail("Unexpected error: \(error)"); break }
                case .foreign: XCTAssertEqual(error as? MCPError, .unsafeRedirect)
                case .invalidSession, .mismatch, .repeated:
                    guard case MCPError.malformedMessage = error else { XCTFail("Unexpected error: \(error)"); break }
                case .unauthorized: XCTAssertEqual(error as? MCPError, .http(status: 401))
                }
            }
            let count = await fixture.replies
            XCTAssertEqual(count, scenario == .mismatch ? 1 : 0)
            await transport.close()
        }
    }

    func testHTTPInFlightPingDoesNotReachTheToolFormHandler() async throws {
        let fixture = PingHTTPFixture(.request)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
            XCTFail("A ping must not be forwarded to the form handler")
            return .error(.init(code: -32601, message: "wrong"))
        }
        let requests = await fixture.replies, reply = try XCTUnwrap(requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
    }

    func testHTTPInFlightPingWorksWithoutAnInteractionHandler() async throws {
        let fixture = PingHTTPFixture(.request)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3))
        XCTAssertNotNil(response.result)
        let requests = await fixture.replies, reply = try XCTUnwrap(requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
    }

    func testHTTPPingReplyRefreshesAuthorizationOnceAfter401() async throws {
        let fixture = PingHTTPFixture(.request, rejectOldReply: true), refresh = PingRefresh()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3))
        XCTAssertNotNil(response.result)
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        XCTAssertEqual(attempts, 1)
    }

    func testHTTPPingReplyNeverRefreshesForAForeign401() async throws {
        let fixture = PingHTTPFixture(.request, rejectOldReply: true, foreignUnauthorized: true), refresh = PingRefresh()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3))
            XCTFail("A foreign authorization challenge must fail")
        } catch { XCTAssertEqual(error as? MCPError, .unsafeRedirect) }
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(attempts, 0)
    }

    func testHTTPPingReplyDoesNotRefreshRepeated401() async throws {
        let fixture = PingHTTPFixture(.request, rejectAllReplies: true), refresh = PingRefresh()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do { _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)); XCTFail("Repeated 401 must fail") } catch {}
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        XCTAssertEqual(attempts, 1)
    }

    func testHTTPFormReplyRefreshesAfter401WithoutChangingTheAnswer() async throws {
        let fixture = PingHTTPFixture(.formOnly, rejectOldReply: true), refresh = PingRefresh()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
            .result(.object(["action": .string("decline")]))
        }
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        XCTAssertEqual(replies.first?.httpBody, replies.last?.httpBody)
        XCTAssertEqual(attempts, 1)
    }

    func testHTTPFormRefreshDoesNotRetryAfterAuthorizationRevocation() async throws {
        let gate = PingHold(), fixture = PingHTTPFixture(.formOnly, rejectOldReply: true), refresh = PingRefresh(gate: gate)
        let fence = MCPReplyFence()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await gate.release(); await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let task = Task {
            try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(10),
                                        authority: MCPReplyAuthority().adding(fence)) { _ in
                .result(.object(["action": .string("decline")]))
            }
        }
        defer { task.cancel() }
        try await wait { await gate.entered }
        fence.invalidate(); await gate.release()
        do { _ = try await task.value; XCTFail("Revocation must prevent a retry") } catch {}
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(attempts, 1)
    }

    func testHTTPPingRefreshCannotSendAfterSessionReplacement() async throws {
        let gate = PingHold(), fixture = PingHTTPFixture(.request, rejectOldReply: true), refresh = PingRefresh(gate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await gate.release(); await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let task = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(10)) }
        defer { task.cancel() }
        try await wait { await gate.entered }
        _ = try await transport.request(.init(id: 3, method: "initialize"))
        await gate.release()
        do { _ = try await task.value; XCTFail("The old session must be cancelled") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        let replies = await fixture.replies, attempts = await refresh.attempts
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(attempts, 1)
    }

    func testHTTPPingWithInvalidParametersReturnsAnErrorWithoutPrompting() async throws {
        let fixture = PingHTTPFixture(.invalidParams)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
            XCTFail("Invalid ping must not reach the form handler")
            return .result(.object([:]))
        }
        let replies = await fixture.replies
        let reply = try XCTUnwrap(replies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual((body["error"] as? [String: Any])?["code"] as? Int, -32602)
    }

    func testModernHTTPRejectsServerPingWithoutCallingTheHandler() async throws {
        let fixture = PingHTTPFixture(.request)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        let metadata: MCPJSONValue = .object(["_meta": .object(["io.modelcontextprotocol/protocolVersion": .string("2026-07-28")])])
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call", params: metadata), timeout: .seconds(3)) { _ in
                XCTFail("A modern server request must not reach the handler")
                return .result(.object([:]))
            }
            XCTFail("A legacy ping on a modern request must be rejected")
        } catch {
            guard case MCPError.capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let replies = await fixture.replies
        XCTAssertTrue(replies.isEmpty)
    }

    func testHTTPDefaultModernWireRejectsLegacyPingWithoutMetadata() async throws {
        let fixture = PingHTTPFixture(.request)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
                XCTFail("Modern wire requests must not reach the legacy interaction handler")
                return .result(.object([:]))
            }
            XCTFail("A legacy ping on the modern wire must be rejected")
        } catch {
            guard case MCPError.capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let replies = await fixture.replies
        XCTAssertTrue(replies.isEmpty)
    }

    func testExplicitLegacyHTTPWireAnswersPingWithoutInitialization() async throws {
        let fixture = PingHTTPFixture(.request)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        defer { Task { await fixture.hold.release(); await transport.close() } }
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3))
        XCTAssertNotNil(response.result)
        let replies = await fixture.replies, reply = try XCTUnwrap(replies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        XCTAssertEqual(reply.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
    }

    func testHTTPPingDoesNotWaitForAPendingForm() async throws {
        let fixture = PingHTTPFixture(.parallel), gate = PingHold()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await gate.release(); await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let task = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(10)) { request in
            XCTAssertEqual(request.method, "elicitation/create")
            await gate.wait()
            return .result(.object(["action": .string("decline")]))
        } }
        defer { task.cancel() }
        try await wait { await gate.entered }
        try await wait { await fixture.replies.count == 1 }
        let replies = await fixture.replies
        let first = try XCTUnwrap(replies.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(first.httpBody)) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, "server-ping")
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        await gate.release()
        let result = try await task.value
        XCTAssertNotNil(result.result)
    }

    func testHTTPFormsStayInOrderWhilePingBypassesThem() async throws {
        let fixture = PingHTTPFixture(.multiple), gate = PingHold(), sequence = PingSequence()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await gate.release(); await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let task = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(10)) { request in
            await sequence.append(request.id)
            if request.id == .string("form") { await gate.wait() }
            return .result(.object(["action": .string("decline")]))
        } }
        defer { task.cancel() }
        try await wait { await gate.entered }
        try await wait { await fixture.replies.count == 1 }
        let before = await sequence.ids
        XCTAssertEqual(before, [.string("form")])
        await gate.release()
        _ = try await task.value
        let after = await sequence.ids
        XCTAssertEqual(after, [.string("form"), .string("form-2")])
    }

    func testDefaultHTTPEventLoaderAnswersPingWhileFormIsPending() async throws {
        PingURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PingURLProtocol.self]
        let endpoint = URL(string: "https://fixture.example/parallel")!, gate = PingHold()
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: MCPSecureURLSessionLoader(configuration: configuration))
        defer { Task { await gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let task = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(10)) { incoming in
            XCTAssertEqual(incoming.method, "elicitation/create")
            await gate.wait()
            return .result(.object(["action": .string("decline")]))
        } }
        defer { task.cancel() }
        try await wait { await gate.entered }
        try await wait { PingURLProtocol.probe.replies().count == 1 }
        let first = try XCTUnwrap(PingURLProtocol.probe.replies().first?.1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: first) as? [String: Any])
        XCTAssertEqual(body["id"] as? String, "ping")
        XCTAssertEqual((body["result"] as? [String: Any])?.count, 0)
        await gate.release()
        let response = try await task.value
        XCTAssertNotNil(response.result)
    }

    func testHTTPPingCannotReplyAfterSessionReinitialization() async throws {
        let fixture = PingHTTPFixture(.standalone, holdReply: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.replyHold.release(); await fixture.hold.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.replyHold.entered }
        _ = try await transport.request(.init(id: 3, method: "initialize"))
        await fixture.replyHold.release()
        try await Task.sleep(for: .milliseconds(150))
        let replies = await fixture.replies
        XCTAssertTrue(replies.isEmpty)
        try await transport.checkHealth()
    }

    func testStdioPingIsIndependentOfTheCompletingToolCall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-ping-end-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("reply")
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                ping={'jsonrpc':'2.0','id':'late','method':'ping'}
                result={'jsonrpc':'2.0','id':r['id'],'result':{'content':[{'type':'text','text':'done'}]}}
                sys.stdout.write(json.dumps(ping)+'\\n'+json.dumps(result)+'\\n'); sys.stdout.flush()
                continue
            elif r.get('id')=='late' and r.get('result')=={}:
                open('\(marker.path)','w').write('received')
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let result = try await client.callTool(name: "example", arguments: .object([:]))
        XCTAssertEqual(result.content.first?.text, "done")
        try await wait { FileManager.default.fileExists(atPath: marker.path) }
        try await transport.checkHealth()
    }

    func testStdioPingDoesNotWaitForAPendingForm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-ping-form-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("ping")
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':'form','method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                print(json.dumps({'jsonrpc':'2.0','id':'ping','method':'ping'}),flush=True)
                p=json.loads(sys.stdin.readline())
                if p.get('id')!='ping' or p.get('result')!={}: sys.exit(9)
                open('\(marker.path)','w').write('received')
                answer=json.loads(sys.stdin.readline())
                out={'result':{'content':[{'type':'text','text':'done' if answer.get('id')=='form' else 'wrong'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsLegacyStdioForm: true)
        let gate = PingHold()
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.callTool(name: "example", arguments: .object([:])) { request in
            XCTAssertEqual(request.method, "elicitation/create")
            await gate.wait()
            return .result(.object(["action": .string("decline")]))
        } }
        defer { task.cancel() }
        try await wait { await gate.entered }
        try await wait { FileManager.default.fileExists(atPath: marker.path) }
        await gate.release()
        let result = try await task.value
        XCTAssertEqual(result.content.first?.text, "done")
    }

    func testModernStdioDoesNotAcceptLegacyServerPing() async throws {
        let script = """
        import json,sys,time
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'result':{'resultType':'complete','supportedVersions':['2026-07-28']}}
            elif m=='tools/list':
                print(json.dumps({'jsonrpc':'2.0','id':'legacy-ping','method':'ping'}),flush=True)
                time.sleep(1); continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do { _ = try await client.listTools(); XCTFail("Modern stdio must reject a legacy server request") } catch {}
    }

    func testCancelledStdioPingCannotSuppressAReusedID() async throws {
        let script = """
        import json,sys
        r=json.loads(sys.stdin.readline())
        ping={'jsonrpc':'2.0','id':'same','method':'ping'}
        cancel={'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':'same'}}
        sys.stdout.write(json.dumps(ping)+'\\n'+json.dumps(cancel)+'\\n'+json.dumps(ping)+'\\n'); sys.stdout.flush()
        answer=json.loads(sys.stdin.readline())
        ok=answer.get('id')=='same' and answer.get('result')=={}
        print(json.dumps({'jsonrpc':'2.0','id':r['id'],'result':{'ok':ok}}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        defer { Task { await transport.close() } }
        let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
        XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
    }

    func testDuplicateOutstandingStdioPingIDsFailClosed() async throws {
        let script = """
        import json,sys,time
        r=json.loads(sys.stdin.readline())
        ping={'jsonrpc':'2.0','id':'duplicate','method':'ping'}
        sys.stdout.write(json.dumps(ping)+'\\n'+json.dumps(ping)+'\\n'); sys.stdout.flush(); time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        defer { Task { await transport.close() } }
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("Duplicate in-flight server IDs must close the connection")
        } catch {
            guard case MCPError.malformedMessage = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testRepeatedStdioPingReuseCannotQueueUnboundedRequests() async throws {
        let script = """
        import json,sys,time
        r=json.loads(sys.stdin.readline())
        ping={'jsonrpc':'2.0','id':'duplicate','method':'ping'}
        print(json.dumps(ping),flush=True)
        time.sleep(0.05)
        sys.stdout.write(json.dumps(ping)+'\\n'+json.dumps(ping)+'\\n'); sys.stdout.flush(); time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        defer { Task { await transport.close() } }
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("Repeated outstanding IDs must close the connection")
        } catch {
            guard case MCPError.malformedMessage = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testSequentialStdioPingsMayReuseCompletedID() async throws {
        let script = """
        import json,sys
        request=json.loads(sys.stdin.readline())
        for _ in range(50):
            print(json.dumps({'jsonrpc':'2.0','id':'reused','method':'ping'}),flush=True)
            reply=json.loads(sys.stdin.readline())
            if reply.get('id')!='reused' or reply.get('result')!={}: sys.exit(7)
        print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'ok':True}}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        defer { Task { await transport.close() } }
        let response = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(5))
        XCTAssertEqual(response.result, .object(["ok": .bool(true)]))
    }

    func testExcessOutstandingStdioPingsFailClosed() async throws {
        let script = """
        import json,sys,time
        r=json.loads(sys.stdin.readline())
        events=[{'jsonrpc':'2.0','id':i,'method':'ping'} for i in range(21)]
        sys.stdout.write(''.join(json.dumps(e)+'\\n' for e in events)); sys.stdout.flush(); time.sleep(1)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        defer { Task { await transport.close() } }
        do {
            _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
            XCTFail("Excess server pings must close the connection")
        } catch { XCTAssertEqual(error as? MCPError, .outputLimitExceeded) }
    }

    func testMalformedStdioPingFailsClosed() async throws {
        for message in [#"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
                        #"{"jsonrpc":"2.0","id":1,"method":"ping","params":[]}"#] {
            let script = """
            import json,sys,time
            r=json.loads(sys.stdin.readline())
            print(sys.argv[1],flush=True); time.sleep(1)
            """
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, message])
            do {
                _ = try await transport.request(.init(id: 1, method: "test"), timeout: .seconds(3))
                XCTFail("Malformed ping must close the connection")
            } catch {
                guard case MCPError.malformedMessage = error else { XCTFail("Unexpected error: \(error)"); await transport.close(); continue }
            }
            await transport.close()
        }
    }

    func testStdioPingCannotReuseAnOutstandingFormID() async throws {
        let script = """
        import json,sys,time
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                form={'jsonrpc':'2.0','id':'same','method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}
                ping={'jsonrpc':'2.0','id':'same','method':'ping'}
                sys.stdout.write(json.dumps(form)+'\\n'+json.dumps(ping)+'\\n'); sys.stdout.flush(); time.sleep(1)
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsLegacyStdioForm: true)
        defer { Task { await client.close() } }
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                try await Task.sleep(for: .seconds(1))
                return .result(.object(["action": .string("decline")]))
            }
            XCTFail("A ping must not reuse an outstanding form ID")
        } catch {
            guard case MCPError.malformedMessage = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }
}
