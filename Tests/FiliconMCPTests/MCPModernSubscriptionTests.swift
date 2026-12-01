import Foundation
import XCTest
@testable import FiliconMCP

private actor ModernSubscriptionGate {
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
}

private actor ModernSubscriptionRefreshCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor ModernResourceSubscriptionFixture: MCPHTTPGuardedDataLoading, MCPHTTPModernSubscriptionLoading {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let rejectResources: Bool
    let rejectList: Bool
    private(set) var filters: [Int: [String: MCPJSONValue]] = [:]
    private(set) var cancelled = Set<Int>()
    private var sinks: [Int: @Sendable (Data?, String?) throws -> Void] = [:]
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    init(rejectResources: Bool = false, rejectList: Bool = false) {
        self.rejectResources = rejectResources; self.rejectList = rejectList
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await loadGuarded(request, authority: .init(), onEvent: nil) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await loadGuarded(request, authority: .init(), onEvent: onEvent)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority, onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int)
        guard rpc["method"] as? String == "server/discover" else { throw MCPError.unavailable("Unexpected request") }
        return response("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"resources\":{\"listChanged\":true,\"subscribe\":true}}}}", sse: false)
    }
    func loadModernSubscription(_ request: URLRequest, authority: MCPReplyAuthority,
                                onEvent: @escaping @Sendable (Data?, String?) throws -> Void) async throws -> MCPHTTPResponse {
        let rpc = try JSONDecoder().decode(MCPJSONValue.self, from: XCTUnwrap(request.httpBody)).objectValue
        guard case .number(let idValue) = rpc?["id"], let id = Int(exactly: idValue),
              let filter = rpc?["params"]?.objectValue?["notifications"]?.objectValue else { throw MCPError.malformedMessage("fixture request") }
        try authority.commit { filters[id] = filter; sinks[id] = onEvent }
        let accepted = filter.filter { key, _ in
            !(rejectResources && key == "resourceSubscriptions") && !(rejectList && key == "resourcesListChanged")
        }
        let ack: MCPJSONValue = .object(["jsonrpc": .string("2.0"), "method": .string("notifications/subscriptions/acknowledged"),
            "params": .object(["_meta": .object(["io.modelcontextprotocol/subscriptionId": .number(Double(id))]), "notifications": .object(accepted)])])
        try onEvent(JSONEncoder().encode(ack), nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelled.contains(id) { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: { Task { await self.stop(id) } }
        try Task.checkCancellation()
        return response("", sse: true)
    }
    func change(id: Int, uri: String) throws {
        let sink = try XCTUnwrap(sinks[id])
        let message: MCPJSONValue = .object(["jsonrpc": .string("2.0"), "method": .string("notifications/resources/updated"),
            "params": .object(["_meta": .object(["io.modelcontextprotocol/subscriptionId": .number(Double(id))]), "uri": .string(uri)])])
        try sink(JSONEncoder().encode(message), nil)
    }
    func stop(_ id: Int) { cancelled.insert(id); sinks.removeValue(forKey: id); waiters.removeValue(forKey: id)?.resume() }
    func stopAll() { for id in Array(waiters.keys) { stop(id) } }
    private func response(_ body: String, sse: Bool) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!)
    }
}

private actor ModernContentSubscriptionFixture: MCPHTTPGuardedDataLoading, MCPHTTPModernSubscriptionLoading {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    private(set) var request: URLRequest?
    private var sink: (@Sendable (Data?, String?) throws -> Void)?
    private var waiter: CheckedContinuation<Void, Never>?
    private var stopped = false
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await loadGuarded(request, authority: .init(), onEvent: nil) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await loadGuarded(request, authority: .init(), onEvent: onEvent)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority, onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int), method = try XCTUnwrap(rpc["method"] as? String)
        let result: String
        switch method {
        case "server/discover": result = #"{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"resources":{"listChanged":true},"prompts":{"listChanged":true}}}"#
        case "resources/list": result = #"{"resultType":"complete","resources":[]}"#
        case "prompts/list": result = #"{"resultType":"complete","prompts":[]}"#
        default: throw MCPError.unavailable("Unexpected request")
        }
        return response("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}", sse: false)
    }
    func loadModernSubscription(_ request: URLRequest, authority: MCPReplyAuthority,
                                onEvent: @escaping @Sendable (Data?, String?) throws -> Void) async throws -> MCPHTTPResponse {
        try authority.commit { self.request = request; sink = onEvent }
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int)
        let ack = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)},\"notifications\":{\"resourcesListChanged\":true,\"promptsListChanged\":true}}}"
        try onEvent(Data(ack.utf8), nil)
        await withTaskCancellationHandler {
            await withCheckedContinuation { if stopped { $0.resume() } else { waiter = $0 } }
        } onCancel: { Task { await self.stop() } }
        try Task.checkCancellation()
        return response("", sse: true)
    }
    func change(_ method: String) throws {
        let request = try XCTUnwrap(request), sink = try XCTUnwrap(sink)
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int)
        try sink(Data("{\"jsonrpc\":\"2.0\",\"method\":\"\(method)\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)}}}".utf8), nil)
    }
    func stop() { stopped = true; waiter?.resume(); waiter = nil }
    private func response(_ body: String, sse: Bool) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!)
    }
}

private actor ModernSubscriptionFixture: MCPHTTPGuardedDataLoading, MCPHTTPModernSubscriptionLoading {
    enum Acknowledgment { case normal, wrongID, rejected, none, partial }
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let acknowledgment: Acknowledgment
    let requiresRefresh: Bool
    let toolGate: ModernSubscriptionGate?
    let listGate: ModernSubscriptionGate?
    let challengeURL: URL?
    let changeDuringCall: Bool
    private(set) var subscription: URLRequest?
    private(set) var attempts: [URLRequest] = []
    private(set) var listings = 0
    private(set) var toolStarts = 0
    private var toolDescription = "original"
    private var sink: (@Sendable (Data?, String?) throws -> Void)?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var stopped = false
    init(acknowledgment: Acknowledgment = .normal, requiresRefresh: Bool = false, toolGate: ModernSubscriptionGate? = nil,
         listGate: ModernSubscriptionGate? = nil, challengeURL: URL? = nil, changeDuringCall: Bool = false) {
        self.acknowledgment = acknowledgment; self.requiresRefresh = requiresRefresh; self.toolGate = toolGate; self.listGate = listGate; self.challengeURL = challengeURL; self.changeDuringCall = changeDuringCall
    }
    func changeToolDefinition() { toolDescription = "changed" }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await reply(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse { try await reply(request) }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority, onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        if object["method"] as? String == "tools/call", let toolGate { await toolGate.wait() }
        try authority.commit {}
        if object["method"] as? String == "tools/call", changeDuringCall {
            try onEvent?(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8))
        }
        return try await reply(request)
    }
    private func reply(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String), id = try XCTUnwrap(object["id"] as? Int)
        let result: String
        switch method {
        case "server/discover":
            result = acknowledgment == .partial
                ? #"{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true},"resources":{"listChanged":true}}}"#
                : #"{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{"listChanged":true}}}"#
        case "tools/list":
            listings += 1
            if let listGate { await listGate.wait() }
            result = "{\"resultType\":\"complete\",\"tools\":[{\"name\":\"send\",\"description\":\"\(toolDescription)\",\"inputSchema\":{\"type\":\"object\"}}]}"
        case "tools/call": toolStarts += 1; result = #"{"resultType":"complete","content":[]}"#
        default: throw MCPError.unavailable("Unexpected request")
        }
        return response(body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}", sse: false)
    }
    func loadModernSubscription(_ request: URLRequest, authority: MCPReplyAuthority,
                                onEvent: @escaping @Sendable (Data?, String?) throws -> Void) async throws -> MCPHTTPResponse {
        try authority.commit { subscription = request; attempts.append(request); sink = onEvent }
        if let challengeURL { throw MCPHTTPStandaloneUnauthorized(endpoint: challengeURL) }
        if requiresRefresh && request.value(forHTTPHeaderField: "Authorization") != "Bearer new" {
            throw MCPHTTPStandaloneUnauthorized(endpoint: endpoint)
        }
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int)
        if acknowledgment != .none {
            let acknowledgedID = acknowledgment == .wrongID ? id + 1 : id
            let allowed = acknowledgment == .rejected ? "false" : "true"
            let notifications = acknowledgment == .partial ? #"{"resourcesListChanged":true}"# : "{\"toolsListChanged\":\(allowed)}"
            try onEvent(Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(acknowledgedID)},\"notifications\":\(notifications)}}".utf8), nil)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if stopped { continuation.resume() } else { waiter = continuation }
            }
        } onCancel: { Task { await self.stop() } }
        try Task.checkCancellation()
        return response(body: "", sse: true)
    }
    func change() throws {
        guard let subscription, let sink else { throw MCPError.unavailable("No active subscription") }
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(subscription.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(rpc["id"] as? Int)
        try sink(Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)}}}".utf8), nil)
    }
    func stop() { stopped = true; waiter?.resume(); waiter = nil }
    private func response(body: String, sse: Bool) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!)
    }
}

extension ModernSubscriptionFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A modern fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

extension ModernResourceSubscriptionFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A modern fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

extension ModernContentSubscriptionFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A modern fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

private struct NoModernSubscriptionLoader: MCPHTTPGuardedDataLoading, MCPLegacySSEDataLoading {
    let fixture: ModernSubscriptionFixture
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await fixture.load(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await fixture.load(request, onEvent: onEvent)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try await fixture.loadGuarded(request, authority: authority, onEvent: onEvent)
    }
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A modern fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

private actor ModernSubscriptionFactory: MCPConnectionFactory {
    private(set) var fixtures: [ModernSubscriptionFixture] = []
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let fixture = ModernSubscriptionFixture()
        fixtures.append(fixture)
        return MCPClient(serverIdentifier: config.identifier, transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
    }
}

private struct SingleModernSubscriptionFactory: MCPConnectionFactory {
    let client: MCPClient
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { client }
}

private final class ModernSubscriptionURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let method = request.value(forHTTPHeaderField: "Mcp-Method") else { return }
        // URLProtocol may expose the uploaded body as a stream; the fixture's
        // ordered requests use IDs 1 (discover), 2 (listen), and 3 (list).
        let id = method == "server/discover" ? 1 : method == "subscriptions/listen" ? 2 : 3
        let sse = method == "subscriptions/listen"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        switch method {
        case "server/discover":
            client?.urlProtocol(self, didLoad: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"tools\":{\"listChanged\":true}}}}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "tools/list":
            client?.urlProtocol(self, didLoad: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[]}}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case "subscriptions/listen":
            let ack = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)},\"notifications\":{\"toolsListChanged\":true}}}\n\n"
            client?.urlProtocol(self, didLoad: Data(ack.utf8))
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
                lock.lock(); let isStopped = stopped; lock.unlock()
                guard !isStopped else { return }
                let change = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)}}}\n\n"
                client?.urlProtocol(self, didLoad: Data(change.utf8))
            }
        default: client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock() }
}

private final class ModernResourceURLHub: @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [Int: ModernResourceURLProtocol] = [:]
    func reset() { lock.lock(); streams.removeAll(); lock.unlock() }
    func set(_ stream: ModernResourceURLProtocol, id: Int) { lock.lock(); streams[id] = stream; lock.unlock() }
    func remove(_ stream: ModernResourceURLProtocol) {
        lock.lock(); streams = streams.filter { $0.value !== stream }; lock.unlock()
    }
    func send(id: Int, uri: String) {
        lock.lock(); let stream = streams[id]; lock.unlock()
        let event = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)},\"uri\":\"\(uri)\"}}\n\n"
        if let stream { stream.client?.urlProtocol(stream, didLoad: Data(event.utf8)) }
    }
}

private final class ModernResourceURLProtocol: URLProtocol, @unchecked Sendable {
    static let hub = ModernResourceURLHub()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let body = Self.body(request),
              let rpc = try? JSONDecoder().decode(MCPJSONValue.self, from: body).objectValue,
              case .number(let rawID) = rpc["id"], let id = Int(exactly: rawID),
              let method = rpc["method"]?.stringValue else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
        }
        let sse = method == "subscriptions/listen"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!, cacheStoragePolicy: .notAllowed)
        if method == "server/discover" {
            let result = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{\"resources\":{\"subscribe\":true}}}}"
            client?.urlProtocol(self, didLoad: Data(result.utf8)); client?.urlProtocolDidFinishLoading(self); return
        }
        guard sse, let uri = rpc["params"]?.objectValue?["notifications"]?.objectValue?["resourceSubscriptions"]?.arrayValue?.first?.stringValue else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
        }
        Self.hub.set(self, id: id)
        let event = "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/subscriptions/acknowledged\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/subscriptionId\":\(id)},\"notifications\":{\"resourceSubscriptions\":[\"\(uri)\"]}}}\n\n"
        client?.urlProtocol(self, didLoad: Data(event.utf8))
    }
    override func stopLoading() { Self.hub.remove(self) }
    private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var body = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }; if count == 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }
}

final class MCPModernSubscriptionTests: XCTestCase {
    func testCompatibleModernHTTPMonitorsToolsAndRetiresChangedCatalog() async throws {
        let fixture = ModernSubscriptionFixture()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.stop(); await client.close() } }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["send"])
        let request = await fixture.subscription
        XCTAssertEqual(request?.value(forHTTPHeaderField: "MCP-Protocol-Version"), MCPProtocol.current)
        do { try await fixture.change() } catch { /* A changed catalog retires the stream synchronously. */ }
        for _ in 0..<200 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Changed tool list must retire the compatible connection")
    }

    func testCompatibleModernHTTPTracksAndCancelsResourceChanges() async throws {
        let fixture = ModernResourceSubscriptionFixture()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close(); await fixture.stopAll() } }
        try await client.connect()
        let listMonitoring = await client.listMonitoringAvailable(.resources)
        XCTAssertEqual(listMonitoring, true)
        let candidate = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(candidate)
        let filters = await fixture.filters
        let id = try XCTUnwrap(filters.first { $0.value["resourceSubscriptions"] == .array([.string("fixture://one")]) }?.key)
        try await fixture.change(id: id, uri: "fixture://one")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(watch.fence).commit {})
        watch.cancel()
        for _ in 0..<200 {
            if await fixture.cancelled.contains(id) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Resource subscription must be cancelled after its last watcher releases it")
    }

    func testCompatibleModernHTTPMonitorsResourceAndPromptLists() async throws {
        let fixture = ModernContentSubscriptionFixture()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close(); await fixture.stop() } }
        try await client.connect()
        let resources = await client.contentListFence(.resources), prompts = await client.contentListFence(.prompts)
        let resourceMonitoring = await client.listMonitoringAvailable(.resources), promptMonitoring = await client.listMonitoringAvailable(.prompts)
        XCTAssertEqual(resourceMonitoring, true); XCTAssertEqual(promptMonitoring, true)
        try await fixture.change("notifications/resources/list_changed")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(prompts).commit {})
        try await fixture.change("notifications/prompts/list_changed")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await client.checkHealth()
    }
    func testPartialAcknowledgmentCannotExposeUnmonitoredTools() async throws {
        for compatible in [false, true] {
            let fixture = ModernSubscriptionFixture(acknowledgment: .partial)
            let transport: any MCPTransport
            if compatible {
                transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                    resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
            } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            let service = MCPService(factory: SingleModernSubscriptionFactory(client: client))
            defer { Task { await service.disconnectAll(); await fixture.stop() } }
            let configTransport: MCPTransportConfiguration = compatible
                ? .legacySSE(url: fixture.endpoint, headerReferences: [:])
                : .streamableHTTP(url: fixture.endpoint, headerReferences: [:])
            try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: configTransport)])
            let catalog = await service.catalog()
            XCTAssertTrue(catalog.tools.isEmpty)
            let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
            await fixture.changeToolDefinition()
            do {
                _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
                XCTFail("An unconfirmed tool subscription must not preserve stale approval")
            } catch {}
            let starts = await fixture.toolStarts, listings = await fixture.listings
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(listings, 0)
        }
    }
    func testModernListStatusReflectsAcknowledgedFilter() async throws {
        for rejected in [false, true] {
            let fixture = ModernResourceSubscriptionFixture(rejectList: rejected)
            let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
            try await client.connect()
            let available = await client.listMonitoringAvailable(.resources)
            let prompts = await client.listMonitoringAvailable(.prompts)
            XCTAssertEqual(available, !rejected)
            XCTAssertEqual(prompts, false)
            await client.close(); await fixture.stopAll()
        }
    }
    func testModernDefaultURLSessionStreamsResourceUpdates() async throws {
        ModernResourceURLProtocol.hub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModernResourceURLProtocol.self]
        let endpoint = URL(string: "https://fixture.example/mcp")!
        let loader = MCPSecureURLSessionLoader(configuration: configuration)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: endpoint, loader: loader))
        defer { Task { await client.close() } }
        let a = try await client.watchResource(uri: "fixture://one", authority: .init())
        let b = try await client.watchResource(uri: "fixture://two", authority: .init())
        let first = try XCTUnwrap(a), second = try XCTUnwrap(b)
        ModernResourceURLProtocol.hub.send(id: 2, uri: "fixture://one")
        for _ in 0..<200 {
            if (try? MCPReplyAuthority().adding(first.fence).commit {}) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(first.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(second.fence).commit {})
        first.cancel()
        try await client.checkHealth()
        second.cancel()
    }
    func testModernHTTPUnacknowledgedResourceLeavesConnectionUsable() async throws {
        let fixture = ModernResourceSubscriptionFixture(rejectResources: true)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close(); await fixture.stopAll() } }
        try await client.connect()
        let watch = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNil(watch)
        let filters = await fixture.filters
        let id = try XCTUnwrap(filters.first { $0.value["resourceSubscriptions"] != nil }?.key)
        for _ in 0..<200 { if await fixture.cancelled.contains(id) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = await fixture.cancelled
        XCTAssertTrue(cancelled.contains(id))
        try await client.checkHealth()
    }
    func testModernHTTPMaintainsIndependentResourceSubscriptions() async throws {
        let fixture = ModernResourceSubscriptionFixture()
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close(); await fixture.stopAll() } }
        try await client.connect()
        let a = try await client.watchResource(uri: "fixture://one", authority: .init())
        let b = try await client.watchResource(uri: "fixture://one", authority: .init())
        let c = try await client.watchResource(uri: "fixture://two", authority: .init())
        let first = try XCTUnwrap(a), second = try XCTUnwrap(b), other = try XCTUnwrap(c)
        let filters = await fixture.filters
        XCTAssertEqual(filters.count, 3)
        let one = try XCTUnwrap(filters.first { $0.value["resourceSubscriptions"] == .array([.string("fixture://one")]) }?.key)
        first.cancel()
        try await fixture.change(id: one, uri: "fixture://one")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(second.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        second.cancel()
        for _ in 0..<200 { if await fixture.cancelled.contains(one) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let cancelled = await fixture.cancelled
        XCTAssertTrue(cancelled.contains(one))
        try await client.checkHealth()
        other.cancel()
    }
    func testModernHTTPSubscribesToContentChangesWithoutRetiringTheConnection() async throws {
        let fixture = ModernContentSubscriptionFixture()
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close(); await fixture.stop() } }
        try await client.connect()
        let capturedRequest = await fixture.request
        let request = try XCTUnwrap(capturedRequest)
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let params = try XCTUnwrap(rpc["params"] as? [String: Any]), flags = try XCTUnwrap(params["notifications"] as? [String: Bool])
        XCTAssertEqual(flags, ["resourcesListChanged": true, "promptsListChanged": true])
        let resources = await client.contentListFence(.resources), prompts = await client.contentListFence(.prompts)
        try await fixture.change("notifications/resources/list_changed")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(prompts).commit {})
        try await fixture.change("notifications/prompts/list_changed")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await client.checkHealth()
        let listed = try await client.listResources()
        XCTAssertEqual(listed, [])
    }
    func testCorrelatedContentChangesInvalidateOnlyTheirOwnFences() throws {
        let feed = MCPContentChangeFeed(), transport = MCPReplyFence(), ready = MCPInteractionDeadline<Void>()
        let state = MCPModernToolsSubscription(id: 7, fence: transport, ready: ready,
            requested: ["resourcesListChanged", "promptsListChanged"], changes: feed)
        let resource = feed.fence(for: .resources), prompt = feed.fence(for: .prompts)
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":7},"notifications":{"resourcesListChanged":true,"promptsListChanged":true}}}"#.utf8))
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":7}}}"#.utf8))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resource).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(prompt).adding(transport).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(feed.fence(for: .resources)).commit {})
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/prompts/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":7}}}"#.utf8))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompt).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(transport).commit {})
    }

    func testUnhonoredContentNotificationFailsClosed() throws {
        let feed = MCPContentChangeFeed(), transport = MCPReplyFence(), ready = MCPInteractionDeadline<Void>()
        let state = MCPModernToolsSubscription(id: 9, fence: transport, ready: ready,
            requested: ["resourcesListChanged", "promptsListChanged"], changes: feed)
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":9},"notifications":{"resourcesListChanged":true}}}"#.utf8))
        XCTAssertThrowsError(try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/prompts/list_changed","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":9}}}"#.utf8)))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(transport).commit {})
    }
    func testResourceUpdatesRevokeOnlyAcknowledgedExactURI() throws {
        let feed = MCPContentChangeFeed(), transport = MCPReplyFence(), ready = MCPInteractionDeadline<Void>()
        let first = try feed.watchResource(uri: "fixture://one")
        let anotherConsumer = try feed.watchResource(uri: "fixture://one")
        let other = try feed.watchResource(uri: "fixture://two")
        let state = MCPModernToolsSubscription(id: 17, fence: transport, ready: ready,
            requested: [], requestedResources: ["fixture://one", "fixture://two"], changes: feed)
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":17},"notifications":{"resourceSubscriptions":["fixture://one"]}}}"#.utf8))
        first.cancel()
        XCTAssertNoThrow(try MCPReplyAuthority().adding(anotherConsumer.fence).commit {})
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":17},"uri":"fixture://one"}}"#.utf8))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(anotherConsumer.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).adding(transport).commit {})
        XCTAssertThrowsError(try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":17},"uri":"fixture://two"}}"#.utf8)))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(transport).commit {})
    }

    func testResourceSubscriptionRejectsUnrequestedOrDuplicateAcknowledgedURIs() throws {
        for uris in [#"["fixture://other"]"#, #"["fixture://one","fixture://one"]"#, #"true"#] {
            let transport = MCPReplyFence(), ready = MCPInteractionDeadline<Void>()
            let state = MCPModernToolsSubscription(id: 18, fence: transport, ready: ready,
                requested: [], requestedResources: ["fixture://one"])
            let message = #"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":18},"notifications":{"resourceSubscriptions":\#(uris)}}}"#
            XCTAssertThrowsError(try state.receive(Data(message.utf8)))
            XCTAssertThrowsError(try MCPReplyAuthority().adding(transport).commit {})
        }
    }
    func testModernHTTPOpensToolsSubscriptionAndRetiresChangedCatalog() async throws {
        let fixture = ModernSubscriptionFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.stop(); await client.close() } }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["send"])
        let request = await fixture.subscription
        let subscription = try XCTUnwrap(request)
        XCTAssertEqual(subscription.httpMethod, "POST")
        XCTAssertEqual(subscription.value(forHTTPHeaderField: "Mcp-Method"), "subscriptions/listen")
        XCTAssertEqual(subscription.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2026-07-28")
        XCTAssertNil(subscription.value(forHTTPHeaderField: "Last-Event-ID"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(subscription.httpBody)) as? [String: Any])
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertEqual((params["notifications"] as? [String: Bool])?["toolsListChanged"], true)
        do { try await fixture.change() } catch {}
        for _ in 0..<200 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Changed tool list did not retire its connection")
    }

    func testBadAcknowledgmentCannotExposeCatalog() async throws {
        for acknowledgment in [ModernSubscriptionFixture.Acknowledgment.wrongID, .rejected] {
            let fixture = ModernSubscriptionFixture(acknowledgment: acknowledgment)
            let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
            do { _ = try await client.listTools(); XCTFail("Invalid subscription must fail closed") } catch {}
            let listings = await fixture.listings
            XCTAssertEqual(listings, 0)
            await client.close()
        }
    }

    func testLoaderWithoutStreamingSupportCannotExposeAdvertisedCatalog() async throws {
        for compatible in [false, true] {
            let fixture = ModernSubscriptionFixture(), loader = NoModernSubscriptionLoader(fixture: fixture)
            let transport: any MCPTransport
            if compatible {
                transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                    resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: loader)
            } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: loader) }
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            do { _ = try await client.listTools(); XCTFail("An unsupported subscription must fail closed") }
            catch { guard case MCPError.capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") } }
            let listings = await fixture.listings
            XCTAssertEqual(listings, 0)
            await client.close()
        }
    }

    func testStreamLossRevokesConnection() async throws {
        let fixture = ModernSubscriptionFixture()
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close() } }
        _ = try await client.listTools()
        await fixture.stop()
        for _ in 0..<200 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A lost subscription must invalidate the catalog")
    }

    func testOtherRequestRetiringConnectionCancelsSubscription() async throws {
        let fixture = ModernSubscriptionFixture(changeDuringCall: true)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await fixture.stop(); await client.close() } }
        _ = try await client.listTools()
        do { _ = try await client.callTool(name: "send", arguments: .object([:])); XCTFail("Changed catalog must fail") } catch {}
        for _ in 0..<100 { if await fixture.stopped { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Retiring the connection must cancel its subscription")
    }

    func testServiceRediscoversAndChangesCatalogVersionAfterNotification() async throws {
        let factory = ModernSubscriptionFactory(), service = MCPService(factory: factory)
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let first = await service.catalog()
        let oldVersion = try XCTUnwrap(first.configurationVersions["fixture"])
        XCTAssertEqual(first.tools.map(\.name), ["send"])
        let fixtures = await factory.fixtures
        let original = try XCTUnwrap(fixtures.first)
        do { try await original.change() } catch {}
        let next = await service.catalog()
        XCTAssertEqual(next.tools.map(\.name), ["send"])
        XCTAssertNotEqual(next.configurationVersions["fixture"], oldVersion)
        let updatedFixtures = await factory.fixtures
        XCTAssertEqual(updatedFixtures.count, 2)
    }

    func testClosingWhileAwaitingAcknowledgmentUnblocksConnect() async throws {
        let fixture = ModernSubscriptionFixture(acknowledgment: .none)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        let ended = expectation(description: "connect ends when closed")
        let task = Task { defer { ended.fulfill() }; try await client.connect() }
        for _ in 0..<300 { if await fixture.subscription != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        await client.close()
        await fulfillment(of: [ended], timeout: 1)
        do { try await task.value; XCTFail("Closed connection must not succeed") } catch {}
        await fixture.stop()
    }

    func testChangeRevokesToolAtHandoffBoundary() async throws {
        let gate = ModernSubscriptionGate(), fixture = ModernSubscriptionFixture(toolGate: gate)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await gate.release(); await fixture.stop(); await client.close() } }
        _ = try await client.listTools()
        let task = Task { try await client.callTool(name: "send", arguments: .object([:]), authority: MCPReplyAuthority(), serverRequestHandler: nil) }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        do { try await fixture.change() } catch {}
        await gate.release()
        do { _ = try await task.value; XCTFail("Changed catalog must prevent the pending handoff") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testStreamLossBeforeCatalogReturnsRejectsStaleCatalog() async throws {
        let gate = ModernSubscriptionGate(), fixture = ModernSubscriptionFixture(listGate: gate)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await gate.release(); await fixture.stop(); await client.close() } }
        let task = Task { try await client.listTools() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        await fixture.stop()
        for _ in 0..<300 {
            do { try await client.checkHealth() } catch { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await gate.release()
        do { _ = try await task.value; XCTFail("A catalog received after stream loss must be rejected") } catch {}
    }

    func testUnauthorizedSubscriptionRefreshesOnceAtTheSameEndpoint() async throws {
        let fixture = ModernSubscriptionFixture(requiresRefresh: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, endpoint, rejected in
                XCTAssertEqual(endpoint, fixture.endpoint); XCTAssertEqual(rejected, "Bearer old")
                return "Bearer new"
            })
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.stop(); await client.close() } }
        _ = try await client.listTools()
        let attempts = await fixture.attempts
        XCTAssertEqual(attempts.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
    }

    func testSubscriptionHeadersCannotResumeOrOverrideRequiredMediaTypes() async throws {
        let fixture = ModernSubscriptionFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint,
            headerReferences: ["Last-Event-ID": "fixture", "Accept": "fixture", "Content-Type": "fixture"],
            secretResolver: { _ in "unexpected" }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.stop(); await client.close() } }
        try await client.connect()
        let stored = await fixture.subscription
        let request = try XCTUnwrap(stored)
        XCTAssertNil(request.value(forHTTPHeaderField: "Last-Event-ID"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testRepeatedUnauthorizedDoesNotRotateIndefinitely() async throws {
        let fixture = ModernSubscriptionFixture(requiresRefresh: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture, authorizationRefresher: { _, _, _ in "Bearer old" })
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        do { try await client.connect(); XCTFail("Repeated rejection must fail") } catch {}
        let attempts = await fixture.attempts
        XCTAssertEqual(attempts.count, 2)
        await client.close()
    }

    func testForeignAuthorizationChallengeCannotTriggerRefresh() async throws {
        let fixture = ModernSubscriptionFixture(challengeURL: URL(string: "https://foreign.example/mcp")!)
        let counter = ModernSubscriptionRefreshCounter()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture, authorizationRefresher: { _, _, _ in
                await counter.increment(); return "Bearer new"
            })
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        do { try await client.connect(); XCTFail("Foreign challenge must fail") }
        catch { XCTAssertEqual(error as? MCPError, .unsafeRedirect) }
        let count = await counter.count
        XCTAssertEqual(count, 0)
        await client.close()
    }

    func testGracefulSubscriptionEndInvalidatesOldLease() throws {
        let fence = MCPReplyFence(), ready = MCPInteractionDeadline<Void>()
        let state = MCPModernToolsSubscription(id: 7, fence: fence, ready: ready)
        try state.receive(Data(#"{"jsonrpc":"2.0","method":"notifications/subscriptions/acknowledged","params":{"_meta":{"io.modelcontextprotocol/subscriptionId":7},"notifications":{"toolsListChanged":true}}}"#.utf8))
        XCTAssertThrowsError(try state.receive(Data(#"{"jsonrpc":"2.0","id":7,"result":{"resultType":"complete","_meta":{"io.modelcontextprotocol/subscriptionId":7}}}"#.utf8)))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(fence).commit {})
    }

    func testCloseDuringAuthorizationRefreshNeverStartsAnotherSubscription() async throws {
        let gate = ModernSubscriptionGate(), fixture = ModernSubscriptionFixture(requiresRefresh: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture, authorizationRefresher: { _, _, _ in
                await gate.wait(); return "Bearer new"
            })
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let task = Task { try await client.connect() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        await client.close()
        await gate.release()
        do { try await task.value; XCTFail("Closed connection must not reconnect") } catch {}
        let attempts = await fixture.attempts
        XCTAssertEqual(attempts.count, 1)
    }

    func testDefaultURLSessionStreamsAcknowledgmentAndChange() async throws {
        let endpoint = URL(string: "https://fixture.example/mcp")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModernSubscriptionURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: endpoint, loader: loader))
        defer { Task { await client.close() } }
        _ = try await client.listTools()
        for _ in 0..<300 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The actual streaming loader did not deliver the change")
    }
}
