import Foundation
import XCTest
@testable import FiliconMCP

private actor StandaloneGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor StandaloneRefreshProbe {
    private(set) var attempts = 0
    func refresh(_ rejected: String) -> String? {
        attempts += 1
        return rejected == "Bearer old" ? "Bearer new" : nil
    }
}

private actor StandaloneRefreshGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func refresh() async -> String? {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
        return "Bearer new"
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor StandaloneRotatingProbe {
    private(set) var current = "Bearer old"
    private(set) var attempts = 0
    func authorization() -> String { current }
    func refresh(_ rejected: String) -> String? {
        attempts += 1
        guard rejected == current else { return current }
        current = current == "Bearer old" ? "Bearer new" : "Bearer third"
        return current
    }
}

private final class StandaloneSynchronousCancellation: @unchecked Sendable {
    private let condition = NSCondition()
    private var action: (@Sendable () -> Void)?
    func install(_ action: @escaping @Sendable () -> Void) {
        condition.lock(); self.action = action; condition.broadcast(); condition.unlock()
    }
    func cancel() {
        condition.lock()
        while action == nil { condition.wait() }
        let action = self.action; condition.unlock()
        action?()
    }
}

private actor LiveStandaloneFixture: MCPHTTPStandaloneLifecycleReporting {
    let endpoint = URL(string: "https://example.test/mcp")!
    let reconnectGate = StandaloneGate()
    let subscribeGate: StandaloneGate?
    let toolGate: StandaloneGate?
    let recheckGate: StandaloneGate?
    let firstListGate: StandaloneGate?
    let initialStreamGate: StandaloneGate?
    private(set) var streams = 0
    private(set) var subscriptions = 0
    private(set) var unsubscriptions = 0
    private(set) var toolStarts = 0
    private(set) var toolAttempts = 0
    private(set) var toolLists = 0
    private var toolDescription = "original"
    private var toolTitle = "Send"
    private var toolRevision = 1
    private var toolTaskSupport = "optional"
    private var toolOutputType = "string"
    private var reversedFields = false
    private let advertiseTools: Bool
    private let rejectStream: Bool
    private let omitCapabilities: Bool
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var disconnected: (@Sendable () -> Void)?
    init(holdSubscribe: Bool = false, advertiseTools: Bool = false, rejectStream: Bool = false,
         holdTool: Bool = false, holdRecheck: Bool = false, holdFirstList: Bool = false, holdInitialStream: Bool = false,
         omitCapabilities: Bool = false) {
        subscribeGate = holdSubscribe ? StandaloneGate() : nil
        toolGate = holdTool ? StandaloneGate() : nil
        recheckGate = holdRecheck ? StandaloneGate() : nil
        firstListGate = holdFirstList ? StandaloneGate() : nil
        initialStreamGate = holdInitialStream ? StandaloneGate() : nil
        self.advertiseTools = advertiseTools; self.rejectStream = rejectStream; self.omitCapabilities = omitCapabilities
    }
    func changeTool() { toolDescription = "changed" }
    func alterTool(_ field: String) {
        switch field {
        case "title": toolTitle = "Send revised"
        case "meta": toolRevision = 2
        case "execution": toolTaskSupport = "required"
        case "output": toolOutputType = "number"
        case "description": toolDescription = " original "
        case "order": reversedFields = true
        default: break
        }
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await loadSessionAware(request, authority: nil, onEvent: nil, serverReply: false, onSessionExpired: {}) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await loadSessionAware(request, authority: nil, onEvent: onEvent, serverReply: false, onSessionExpired: {})
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try await loadSessionAware(request, authority: authority, onEvent: onEvent, serverReply: false, onSessionExpired: {})
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit {}; return response(status: 202, body: "")
    }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        if serverReply { return try await loadServerReply(request, authority: authority ?? .init()) }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String), id = object["id"] as? Int ?? 0
        if method == "tools/call" {
            toolAttempts += 1
            if let toolGate { await toolGate.wait() }
        }
        try (authority ?? .init()).commit {
            if method == "resources/subscribe" { subscriptions += 1 }
            if method == "resources/unsubscribe" { unsubscriptions += 1 }
            if method == "tools/list" { toolLists += 1 }
            if method == "tools/call" { toolStarts += 1 }
        }
        if method == "resources/subscribe", let subscribeGate { await subscribeGate.wait() }
        if method == "tools/list", toolLists == 1, let firstListGate { await firstListGate.wait() }
        if method == "tools/list", toolLists > 1, let recheckGate { await recheckGate.wait() }
        if method == "notifications/initialized" { return response(status: 202, body: "") }
        let value: String
        if method == "initialize" {
            let tools = advertiseTools ? #", "tools":{"listChanged":true}"# : ""
            value = omitCapabilities ? #"{"protocolVersion":"2025-11-25"}"# : "{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"resources\":{\"subscribe\":true,\"listChanged\":true},\"prompts\":{\"listChanged\":true}\(tools)}}"
        } else if method == "tools/list" {
            let fields = ["\"name\":\"send\"", "\"description\":\"\(toolDescription)\"", "\"inputSchema\":{\"type\":\"object\"}",
                "\"title\":\"\(toolTitle)\"", "\"_meta\":{\"example.com/revision\":\(toolRevision)}",
                "\"execution\":{\"taskSupport\":\"\(toolTaskSupport)\"}", "\"outputSchema\":{\"type\":\"\(toolOutputType)\"}"]
            value = "{\"tools\":[{" + (reversedFields ? fields.reversed().joined(separator: ",") : fields.joined(separator: ",")) + "}]}"
        } else if method == "tools/call" { value = #"{"content":[{"type":"text","text":"sent"}]}"# }
        else { value = #"{}"# }
        return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(value)}")
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent, onRetry: onRetry,
            onConnected: {}, onDisconnected: {}, onSessionExpired: onSessionExpired)
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onConnected: @escaping @Sendable () -> Void, onDisconnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try authority.commit { streams += 1 }
        if rejectStream { return response(status: 405, body: "") }
        if streams == 1, let initialStreamGate { await initialStreamGate.wait() }
        if streams > 1 { await reconnectGate.wait() }
        try Task.checkCancellation(); try authority.commit {}
        onConnected(); disconnected = onDisconnected
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = $0 }
        } onCancel: { Task { await self.drop() } }
    }
    func drop() {
        disconnected?(); disconnected = nil
        waiter?.resume(throwing: URLError(.networkConnectionLost)); waiter = nil
    }
    private func response(status: Int, body: String) -> MCPHTTPResponse {
        let headers = status == 200 ? ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"] : [:]
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status,
            httpVersion: nil, headerFields: headers)!)
    }
}

private struct StandaloneClientFactory: MCPConnectionFactory {
    let client: MCPClient
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { client }
}

private struct FreshStandaloneClientFactory: MCPConnectionFactory {
    let fixture: LiveStandaloneFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        return MCPClient(serverIdentifier: config.identifier, transport: transport)
    }
}

/// An older loader can report headers but has not opted in to synchronous
/// disconnect reporting; it must never establish a reliable watch.
private actor UnverifiedStandaloneLoader: MCPHTTPStandaloneEventLoading {
    let fixture = LiveStandaloneFixture()
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await fixture.load(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await fixture.load(request, onEvent: onEvent)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try await fixture.loadGuarded(request, authority: authority, onEvent: onEvent)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try await fixture.loadServerReply(request, authority: authority)
    }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await fixture.loadSessionAware(request, authority: authority, onEvent: onEvent, serverReply: serverReply, onSessionExpired: onSessionExpired)
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await fixture.loadStandaloneEvents(request, authority: authority, onEvent: onEvent,
            onRetry: onRetry, onSessionExpired: onSessionExpired)
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onConnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await fixture.loadStandaloneEvents(request, authority: authority, onEvent: onEvent, onRetry: onRetry,
            onConnected: onConnected, onDisconnected: {}, onSessionExpired: onSessionExpired)
    }
}

private actor StandaloneFixture: MCPHTTPStandaloneEventLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let gate = StandaloneGate()
    private(set) var streams: [URLRequest] = []
    private(set) var replies: [URLRequest] = []
    private(set) var toolStarts = 0
    private(set) var changeDelivered = false
    private(set) var subscriptions = 0
    private let rejectStream: Bool
    private let unauthorizedEndpoint: URL?
    private let unauthorizedAsResponse: Bool
    private let contentChanges: Bool
    private let advertiseResources: Bool
    init(rejectStream: Bool = false, unauthorizedEndpoint: URL? = nil, unauthorizedAsResponse: Bool = false,
         contentChanges: Bool = false, advertiseResources: Bool = false) {
        self.rejectStream = rejectStream; self.unauthorizedEndpoint = unauthorizedEndpoint
        self.unauthorizedAsResponse = unauthorizedAsResponse; self.contentChanges = contentChanges
        self.advertiseResources = advertiseResources
    }

    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try handle(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse { try handle(request) }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit { try handle(request) }
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit { replies.append(request) }
        return response(status: 202, headers: [:], body: "")
    }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        if serverReply { return try await loadServerReply(request, authority: authority ?? .init()) }
        return try (authority ?? MCPReplyAuthority()).commit { try handle(request) }
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try authority.commit { streams.append(request) }
        if let unauthorizedEndpoint { throw MCPHTTPStandaloneUnauthorized(endpoint: unauthorizedEndpoint) }
        if unauthorizedAsResponse {
            if request.value(forHTTPHeaderField: "Authorization") != "Bearer new" {
                return response(status: 401, headers: ["Content-Type": "application/json"], body: "")
            }
            await gate.wait()
            return response(status: 200, headers: ["Content-Type": "text/event-stream"], body: "")
        }
        if rejectStream { throw MCPError.http(status: 405) }
        if streams.count == 1 {
            onRetry(1)
            try onEvent(nil, "cursor-1")
            try onEvent(Data(#"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"unscoped"}}"#.utf8), "cursor-2")
            return response(status: 200, headers: ["Content-Type": "text/event-stream"], body: "")
        }
        await gate.wait()
        if contentChanges {
            try onEvent(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/list_changed"}"#.utf8), "resource-change")
            try onEvent(Data(#"{"jsonrpc":"2.0","method":"notifications/prompts/list_changed"}"#.utf8), "prompt-change")
            changeDelivered = true
            try await Task.sleep(for: .seconds(60))
        }
        do { try onEvent(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8), "cursor-3") }
        catch { changeDelivered = true; throw error }
        changeDelivered = true
        throw MCPError.toolCatalogChanged
    }
    private func handle(_ request: URLRequest) throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String), id = object["id"] as? Int ?? 0
        if method == "notifications/initialized" { return response(status: 202, headers: [:], body: "") }
        if method == "tools/call" { toolStarts += 1 }
        if method == "resources/subscribe" { subscriptions += 1 }
        let result = method == "initialize" ? (advertiseResources
            ? #"{"protocolVersion":"2025-11-25","capabilities":{"resources":{"subscribe":true,"listChanged":true}}}"#
            : #"{"protocolVersion":"2025-11-25"}"#)
            : (["resources/subscribe", "resources/unsubscribe"].contains(method) ? #"{}"# : #"{"content":[]}"#)
        let headers = method == "initialize" ? ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"] : ["Content-Type": "application/json"]
        return response(status: 200, headers: headers, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}")
    }
    private func response(status: Int, headers: [String: String], body: String) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

private final class StandaloneURLProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var stream: StandaloneURLProtocol?
    func reset() { lock.lock(); requests = []; stream = nil; lock.unlock() }
    func record(_ request: URLRequest) -> Int {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        return requests.filter { $0.httpMethod == "GET" }.count
    }
    func all() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    func setStream(_ value: StandaloneURLProtocol) { lock.lock(); stream = value; lock.unlock() }
    func remove(_ value: StandaloneURLProtocol) { lock.lock(); if stream === value { stream = nil }; lock.unlock() }
    func disconnect() {
        lock.lock(); let value = stream; lock.unlock()
        if let value { value.client?.urlProtocol(value, didFailWithError: URLError(.networkConnectionLost)) }
    }
}

private final class StandaloneURLProtocol: URLProtocol, @unchecked Sendable {
    static let probe = StandaloneURLProbe()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let count = Self.probe.record(request)
        if request.httpMethod == "GET" {
            if url.path == "/watch" {
                Self.probe.setStream(self)
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                return
            }
            if ["/reply-auth", "/reply-auth-always"].contains(url.path) {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                               headerFields: ["Content-Type": "text/event-stream"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"id: request-1\ndata: {"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{}}\n\n"#.replacingOccurrences(of: "\\n", with: "\n").utf8))
                return
            }
            if url.path == "/auth-recover" {
                let allowed = count == 2 || count >= 4
                let response = HTTPURLResponse(url: url, statusCode: allowed ? 200 : 401, httpVersion: nil,
                    headerFields: ["Content-Type": allowed ? "text/event-stream" : "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if count == 2 {
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in
                        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                } else if !allowed { client?.urlProtocolDidFinishLoading(self) }
                return
            }
            if ["/auth", "/auth-always"].contains(url.path) {
                let allowed = url.path == "/auth" && request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
                let response = HTTPURLResponse(url: url, statusCode: allowed ? 200 : 401, httpVersion: nil,
                    headerFields: ["Content-Type": allowed ? "text/event-stream" : "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !allowed { client?.urlProtocolDidFinishLoading(self) }
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = count == 1 ? "retry: 1\nid: cursor-a\ndata:\n\n" :
                "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n"
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            if count == 1 { client?.urlProtocolDidFinishLoading(self) }
            return
        }
        let initialize = request.value(forHTTPHeaderField: "Mcp-Method") == "initialize"
        if url.path == "/watch", request.value(forHTTPHeaderField: "Mcp-Method") == "resources/subscribe" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":2,"result":{}}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if ["/reply-auth", "/reply-auth-always"].contains(url.path), !initialize,
           request.value(forHTTPHeaderField: "Mcp-Method") == nil {
            let accepted = url.path == "/reply-auth" && request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
            let response = HTTPURLResponse(url: url, statusCode: accepted ? 202 : 401, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let headers = initialize ? ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"] : ["Content-Type": "application/json"]
        let response = HTTPURLResponse(url: url, statusCode: initialize ? 200 : 202, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if initialize {
            let body = url.path == "/watch"
                ? #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25","capabilities":{"resources":{"subscribe":true,"listChanged":true}}}}"#
                : #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#
            client?.urlProtocol(self, didLoad: Data(body.utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { Self.probe.remove(self) }
}

final class MCPStandaloneEventTests: XCTestCase {
    func testStreamLossImmediatelyRejectsPreviouslyReviewedTools() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await fixture.reconnectGate.release(); await service.disconnectAll(); await fixture.drop() } }
        try await client.connect()
        try await wait { await transport.legacyEventStreamAvailable() }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.map(\.name), ["send"])
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        await fixture.drop()
        do { try await service.requireConfigurationVersion(version, serverIdentifier: "fixture"); XCTFail("The reviewed catalog must already be invalid") }
        catch {}
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
            XCTFail("A reviewed catalog must not survive an event-stream gap")
        } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testUnavailableStreamRechecksToolDefinitionBeforeDispatch() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.map(\.name), ["send"])
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        try await wait { await fixture.streams == 1 }
        await fixture.changeTool()
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
            XCTFail("Changed tool definition must require fresh review")
        } catch {}
        let starts = await fixture.toolStarts, lists = await fixture.toolLists
        XCTAssertEqual(starts, 0)
        XCTAssertGreaterThanOrEqual(lists, 2)
    }

    func testUnmonitoredCatalogRejectsChangesBeyondDisplayedFields() async throws {
        for field in ["title", "meta", "execution", "output", "description"] {
            let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
            let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            let service = MCPService(factory: StandaloneClientFactory(client: client))
            try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
                transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
            let catalog = await service.catalog()
            XCTAssertEqual(catalog.tools.map(\.name), ["send"])
            let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
            await fixture.alterTool(field)
            do {
                _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
                XCTFail("Changed \(field) must invalidate the reviewed catalog")
            } catch {}
            let starts = await fixture.toolStarts
            XCTAssertEqual(starts, 0, "Changed \(field) must prevent dispatch")
            await service.disconnectAll()
        }
    }

    func testUnmonitoredCatalogDoesNotTreatJSONKeyOrderAsAChange() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        await fixture.alterTool("order")
        _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 1)
    }

    func testDiscoveryDigestDoesNotChangePublicDescriptorEncodingOrEquality() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let descriptors = try await client.listTools()
        let descriptor = try XCTUnwrap(descriptors.first)
        XCTAssertEqual(descriptor.sourceDigest?.count, 32)
        let data = try JSONEncoder().encode(descriptor)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["sourceDigest"])
        let restored = try JSONDecoder().decode(MCPToolDescriptor.self, from: data)
        XCTAssertNil(restored.sourceDigest)
        XCTAssertEqual(restored, descriptor)
        XCTAssertEqual(Set([restored, descriptor]).count, 1)
    }

    func testMissingCapabilitiesDoesNotAssumeToolCatalogIsImmutable() async throws {
        let fixture = LiveStandaloneFixture(rejectStream: true, omitCapabilities: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.map(\.name), ["send"])
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        await fixture.changeTool()
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
            XCTFail("Missing capabilities cannot establish an immutable catalog")
        } catch {}
        let starts = await fixture.toolStarts, lists = await fixture.toolLists
        XCTAssertEqual(starts, 0)
        XCTAssertGreaterThanOrEqual(lists, 2)
    }

    func testUnavailableStreamAllowsUnchangedToolAfterRecheck() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog()
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        try await wait { await fixture.streams == 1 }
        _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
        let starts = await fixture.toolStarts, lists = await fixture.toolLists
        XCTAssertEqual(starts, 1)
        XCTAssertGreaterThanOrEqual(lists, 2)
    }

    func testChangedUnmonitoredToolIsRediscoveredWithNewApprovalVersion() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true)
        let service = MCPService(factory: FreshStandaloneClientFactory(fixture: fixture))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let first = await service.catalog(), oldVersion = try XCTUnwrap(first.configurationVersions["fixture"])
        await fixture.changeTool()
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: oldVersion)
            XCTFail("Changed tool must retire the old catalog")
        } catch {}
        var fresh = await service.catalog()
        for _ in 0..<200 where fresh.tools.first?.description != "changed" {
            try await Task.sleep(for: .milliseconds(10))
            fresh = await service.catalog()
        }
        XCTAssertEqual(fresh.tools.first?.description, "changed")
        let newVersion = try XCTUnwrap(fresh.configurationVersions["fixture"])
        XCTAssertNotEqual(newVersion, oldVersion)
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: oldVersion)
            XCTFail("The old approval must remain invalid after rediscovery")
        } catch {}
        _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: newVersion)
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 1)
    }

    func testStreamLossBeforeToolHandoffRejectsCall() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, holdTool: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await fixture.toolGate?.release(); await fixture.reconnectGate.release(); await service.disconnectAll(); await fixture.drop() } }
        try await client.connect()
        try await wait { await transport.legacyEventStreamAvailable() }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version) }
        try await wait { await fixture.toolAttempts == 1 }
        await fixture.drop(); await fixture.toolGate?.release()
        do { _ = try await task.value; XCTFail("The stream gap must revoke the pending tool handoff") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testCancellationDuringUnmonitoredCatalogRecheckDoesNotStartTool() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, rejectStream: true, holdRecheck: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await fixture.recheckGate?.release(); await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.callTool(server: "fixture", name: "send", arguments: .object([:]), expectedConfigurationVersion: version) }
        try await wait { await fixture.toolLists >= 2 }
        task.cancel(); await fixture.recheckGate?.release()
        do { _ = try await task.value; XCTFail("Cancellation must revoke the pending tool handoff") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testCatalogRetriesWhenIdleStreamConnectsDuringDiscovery() async throws {
        let fixture = LiveStandaloneFixture(advertiseTools: true, holdFirstList: true, holdInitialStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let service = MCPService(factory: StandaloneClientFactory(client: client))
        defer { Task { await fixture.firstListGate?.release(); await fixture.initialStreamGate?.release(); await fixture.reconnectGate.release(); await service.disconnectAll(); await fixture.drop() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]), enabled: true)])
        let task = Task { await service.catalog() }
        try await wait {
            let lists = await fixture.toolLists, streams = await fixture.streams
            return lists == 1 && streams == 1
        }
        await fixture.initialStreamGate?.release()
        try await wait { await transport.legacyEventStreamAvailable() }
        await fixture.firstListGate?.release()
        let catalog = await task.value, lists = await fixture.toolLists
        XCTAssertEqual(catalog.tools.map(\.name), ["send"])
        XCTAssertGreaterThanOrEqual(lists, 2)
    }
    func testLegacyCustomLoaderWithoutLossGuaranteeDoesNotClaimMonitoring() async throws {
        let loader = UnverifiedStandaloneLoader(), fixture = await loader.fixture
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: loader)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.reconnectGate.release(); await client.close(); await fixture.drop() } }
        try await client.connect()
        try await wait { await fixture.streams == 1 }
        let watch = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNil(watch)
        let status = await client.listMonitoringAvailable(.resources)
        let starts = await fixture.subscriptions
        XCTAssertEqual(status, false)
        XCTAssertEqual(starts, 0)
        try await client.checkHealth()
    }
    func testDefaultURLSessionCanBeCancelledSynchronouslyFromConnectedCallback() async throws {
        StandaloneURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration)
        var request = URLRequest(url: URL(string: "https://example.test/watch")!)
        request.httpMethod = "GET"; request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let outbound = request, cancellation = StandaloneSynchronousCancellation(), completion = MCPInteractionDeadline<Void>()
        let operation = Task {
            defer { completion.succeed(()) }
            _ = try? await loader.loadStandaloneEvents(outbound, authority: .init(), onEvent: { _, _ in },
                onRetry: { _ in }, onConnected: { cancellation.cancel() }, onDisconnected: {}, onSessionExpired: {})
        }
        cancellation.install { operation.cancel() }
        defer { operation.cancel() }
        try await completion.run(seconds: 2) { try await Task.sleep(for: .seconds(10)); throw MCPError.timeout }
    }
    func testRetiredStreamCallbacksCannotReviveOrRevokeNewGeneration() throws {
        let feed = MCPContentChangeFeed(), old = MCPStandaloneMonitoring(feed: feed)
        let oldAttempt = old.beginAttempt(); old.connected(oldAttempt)
        let oldValue = try old.makeWatch(uri: "fixture://one", feed: feed)
        let oldWatch = try XCTUnwrap(oldValue)
        old.retire()
        XCTAssertThrowsError(try MCPReplyAuthority().adding(oldWatch.fence).commit {})
        let replacement = MCPStandaloneMonitoring(feed: feed), priorAttempt = replacement.beginAttempt()
        replacement.connected(priorAttempt); replacement.disconnected(priorAttempt)
        let newAttempt = replacement.beginAttempt()
        replacement.connected(newAttempt)
        let newValue = try replacement.makeWatch(uri: "fixture://one", feed: feed)
        let newWatch = try XCTUnwrap(newValue)
        old.connected(oldAttempt); old.disconnected(oldAttempt)
        replacement.connected(priorAttempt); replacement.disconnected(priorAttempt)
        XCTAssertFalse(old.isAvailable())
        XCTAssertNoThrow(try MCPReplyAuthority().adding(newWatch.fence).commit {})
        replacement.disconnected(newAttempt)
        XCTAssertThrowsError(try MCPReplyAuthority().adding(newWatch.fence).commit {})
        XCTAssertNil(try replacement.makeWatch(uri: "fixture://one", feed: feed))
    }
    func testDefaultURLSessionStreamLossRevokesWatchedResult() async throws {
        StandaloneURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/watch")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true,
            loader: MCPSecureURLSessionLoader(configuration: configuration))
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        try await wait { await transport.legacyEventStreamAvailable() }
        let initialStatus = await client.listMonitoringAvailable(.resources)
        XCTAssertEqual(initialStatus, true)
        let value = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(value)
        let list = await client.contentListFence(.resources)
        StandaloneURLProtocol.probe.disconnect()
        try await wait { (try? MCPReplyAuthority().adding(watch.fence).commit {}) == nil }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(list).commit {})
        try await client.checkHealth()
        watch.cancel()
    }
    func testStreamGapImmediatelyRevokesWatchesAndRevalidatesListsOnReconnect() async throws {
        let fixture = LiveStandaloneFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.reconnectGate.release(); await client.close(); await fixture.drop() } }
        try await client.connect()
        try await wait { await transport.legacyEventStreamAvailable() }
        let watched = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(watched)
        let resources = await client.contentListFence(.resources), prompts = await client.contentListFence(.prompts)
        await fixture.drop()
        XCTAssertThrowsError(try MCPReplyAuthority().adding(watch.fence).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        let gapStatus = await client.listMonitoringAvailable(.resources)
        XCTAssertEqual(gapStatus, false)
        let unavailable = try await client.watchResource(uri: "fixture://two", authority: .init())
        XCTAssertNil(unavailable)
        let gapList = await client.contentListFence(.resources)
        await fixture.reconnectGate.release()
        try await wait { await transport.legacyEventStreamAvailable() }
        let resumedStatus = await client.listMonitoringAvailable(.resources)
        XCTAssertEqual(resumedStatus, true)
        XCTAssertThrowsError(try MCPReplyAuthority().adding(gapList).commit {})
        let resumed = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNotNil(resumed)
        try await client.checkHealth()
        watch.cancel(); resumed?.cancel()
    }

    func testStreamGapDuringSubscribeDoesNotReturnAValidWatch() async throws {
        let fixture = LiveStandaloneFixture(holdSubscribe: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await fixture.subscribeGate?.release(); await fixture.reconnectGate.release(); await client.close(); await fixture.drop() } }
        try await client.connect()
        try await wait { await transport.legacyEventStreamAvailable() }
        let task = Task { try await client.watchResource(uri: "fixture://one", authority: .init()) }
        try await wait { await fixture.subscriptions == 1 }
        await fixture.drop(); await fixture.subscribeGate?.release()
        do { _ = try await task.value; XCTFail("A watch spanning a stream gap must be rejected") } catch {}
        let unsubscriptions = await fixture.unsubscriptions
        XCTAssertEqual(unsubscriptions, 1)
        try await client.checkHealth()
    }
    func testRejectedStandaloneStreamCannotAdvertiseResourceMonitoring() async throws {
        let fixture = StandaloneFixture(rejectStream: true, advertiseResources: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        try await wait { await fixture.streams.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        let watch = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNil(watch, "A 405 GET cannot deliver idle update notifications")
        let listStatus = await client.listMonitoringAvailable(.resources)
        XCTAssertEqual(listStatus, false)
        let starts = await fixture.subscriptions
        XCTAssertEqual(starts, 0)
        try await client.checkHealth()
    }
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<500 { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Timed out waiting for standalone stream")
    }

    func testStandaloneContentChangesRevokeOnlyContentFences() async throws {
        let fixture = StandaloneFixture(contentChanges: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let changes = MCPContentChangeFeed()
        await transport.setContentChangeFeed(changes)
        defer { Task { await fixture.gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let resources = changes.fence(for: .resources)
        let prompts = changes.fence(for: .prompts)
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.streams.count >= 2 }
        await fixture.gate.release()
        try await wait { await fixture.changeDelivered }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await transport.checkHealth()
    }

    func testResumesAfterReplyAndRevokesToolsOnListChange() async throws {
        let fixture = StandaloneFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.streams.count >= 2 }
        let streams = await fixture.streams, replies = await fixture.replies
        XCTAssertEqual(streams[0].httpMethod, "GET")
        XCTAssertEqual(streams[0].value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(streams[0].value(forHTTPHeaderField: "MCP-Session-Id"), "fixture-session")
        XCTAssertEqual(streams[1].value(forHTTPHeaderField: "Last-Event-ID"), "cursor-2")
        let reply = try XCTUnwrap(replies.first)
        XCTAssertEqual(reply.httpMethod, "POST")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
        XCTAssertEqual((object["result"] as? [String: Any])?["action"] as? String, "cancel")
        await fixture.gate.release()
        try await wait { await fixture.changeDelivered }
        do { _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(1), authority: .init(), serverRequestHandler: nil); XCTFail("Changed catalog must reject the tool") }
        catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testDefaultURLSessionResumesPrimedStreamAndClosesChangedCatalog() async throws {
        StandaloneURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/mcp")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: MCPSecureURLSessionLoader(configuration: configuration))
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }.count >= 2 }
        try await wait { do { try await transport.checkHealth(); return false } catch { return true } }
        let streams = StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }
        XCTAssertEqual(streams[1].value(forHTTPHeaderField: "Last-Event-ID"), "cursor-a")
        do { try await transport.checkHealth(); XCTFail("Changed tools must retire the transport") }
        catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
    }

    func testUnauthorizedStandaloneStreamRefreshesAndReconnects() async throws {
        StandaloneURLProtocol.probe.reset()
        let refresh = StandaloneRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/auth")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer new" }.count > 0 }
        let streams = StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }
        XCTAssertEqual(streams.first?.value(forHTTPHeaderField: "Authorization"), "Bearer old")
        XCTAssertEqual(streams.last?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
        let attempts = await refresh.attempts
        XCTAssertEqual(attempts, 1)
        try await transport.checkHealth()
    }

    func testRepeated401RetiresListenerWithoutRepeatedRefresh() async throws {
        StandaloneURLProtocol.probe.reset()
        let refresh = StandaloneRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/auth-always")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { do { try await transport.checkHealth(); return false } catch { return true } }
        do { try await transport.checkHealth(); XCTFail("Repeated 401 must retire the listener") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 401)) }
        let count = await refresh.attempts
        XCTAssertEqual(count, 1)
        XCTAssertEqual(StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }.count, 2)
    }

    func testAcceptedStreamAllowsLaterCredentialRefreshAfterDisconnect() async throws {
        StandaloneURLProtocol.probe.reset()
        let refresh = StandaloneRotatingProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/auth-recover")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "unused" }, loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationResolver: { _, _ in await refresh.authorization() },
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }.count >= 4 }
        let streams = StandaloneURLProtocol.probe.all().filter { $0.httpMethod == "GET" }
        XCTAssertEqual(streams.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer old", "Bearer new", "Bearer new", "Bearer third"])
        let count = await refresh.attempts
        XCTAssertEqual(count, 2)
        try await transport.checkHealth()
    }

    func testUnauthorizedStandaloneReplyRefreshesAndReplaysUnacknowledgedRequest() async throws {
        StandaloneURLProtocol.probe.reset()
        let refresh = StandaloneRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/reply-auth")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait {
            StandaloneURLProtocol.probe.all().contains {
                $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil
                    && $0.value(forHTTPHeaderField: "Authorization") == "Bearer new"
            }
        }
        let requests = StandaloneURLProtocol.probe.all()
        let replies = requests.filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }
        XCTAssertEqual(replies.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        let count = await refresh.attempts
        XCTAssertEqual(count, 1)
        try await transport.checkHealth()
    }

    func testRepeatedUnauthorizedStandaloneReplyDoesNotRotateAgain() async throws {
        StandaloneURLProtocol.probe.reset()
        let refresh = StandaloneRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StandaloneURLProtocol.self]
        let endpoint = URL(string: "https://example.test/reply-auth-always")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { do { try await transport.checkHealth(); return false } catch { return true } }
        do { try await transport.checkHealth(); XCTFail("Repeated reply 401 must retire listener") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 401)) }
        let count = await refresh.attempts
        XCTAssertEqual(count, 1)
        let requests = StandaloneURLProtocol.probe.all()
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.count, 2)
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }.count, 2)
    }

    func testForeignStandaloneChallengeNeverRefreshes() async throws {
        let fixture = StandaloneFixture(unauthorizedEndpoint: URL(string: "https://other.example.test/mcp")!)
        let refresh = StandaloneRefreshProbe()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { do { try await transport.checkHealth(); return false } catch { return true } }
        do { try await transport.checkHealth(); XCTFail("Foreign challenge must fail closed") }
        catch { XCTAssertEqual(error as? MCPError, .unsafeRedirect) }
        let count = await refresh.attempts
        XCTAssertEqual(count, 0)
    }

    func testCustomStandaloneLoaderCanReturnVerified401Response() async throws {
        let fixture = StandaloneFixture(unauthorizedAsResponse: true), refresh = StandaloneRefreshProbe()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await fixture.gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.streams.count >= 2 }
        let streams = await fixture.streams, count = await refresh.attempts
        XCTAssertEqual(streams.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        XCTAssertEqual(count, 1)
        try await transport.checkHealth()
    }

    func testReinitializationDuringStandaloneRefreshCannotStartOldGet() async throws {
        let endpoint = URL(string: "https://example.test/mcp")!
        let fixture = StandaloneFixture(unauthorizedEndpoint: endpoint), gate = StandaloneRefreshGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, _ in await gate.refresh() })
        defer { Task { await gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await gate.entered }
        _ = try await transport.request(.init(id: 2, method: "initialize"))
        await gate.release()
        try await Task.sleep(for: .milliseconds(200))
        let streams = await fixture.streams
        XCTAssertEqual(streams.count, 1)
        try await transport.checkHealth()
    }

    func testMethodNotAllowedStopsListeningWithoutClosingSession() async throws {
        let fixture = StandaloneFixture(rejectStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.streams.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        let count = await fixture.streams.count
        XCTAssertEqual(count, 1)
        try await transport.checkHealth()
    }

    func testOldListenerCannotRetireReinitializedSession() async throws {
        let fixture = StandaloneFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        defer { Task { await fixture.gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        try await transport.notify(.init(method: "notifications/initialized"))
        try await wait { await fixture.streams.count >= 2 }
        _ = try await transport.request(.init(id: 2, method: "initialize"))
        await fixture.gate.release()
        try await wait { await fixture.changeDelivered }
        try await transport.checkHealth()
        _ = try await transport.request(.init(id: 3, method: "tools/call"), timeout: .seconds(1), authority: .init(), serverRequestHandler: nil)
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 1)
    }
}
