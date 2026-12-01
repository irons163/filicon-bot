import Foundation
import XCTest
@testable import FiliconMCP

private actor LegacySSEGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private actor LegacySSERefreshProbe {
    private(set) var attempts = 0
    func refresh(_ rejected: String) -> String? { attempts += 1; return rejected == "Bearer old" ? "Bearer new" : nil }
}

private actor CompatibleStreamableInteractionFixture: MCPLegacySSEDataLoading, MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://fixture.example/sse")!
    let mode: String
    private(set) var initialization: MCPJSONValue?
    private(set) var calls = 0
    private(set) var callParameters: [MCPJSONValue?] = []
    private(set) var replies = 0
    private var callID: MCPJSONValue?
    private var callMethod = "tools/call"
    private var interactionEvent: Data?
    private var callback: (@Sendable (Data) throws -> Void)?
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    init(mode: String) { self.mode = mode }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await process(request, onEvent: nil) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await process(request, onEvent: onEvent)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        return try await process(request, onEvent: onEvent)
    }
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("The streamable fixture must not fall back to old SSE")
        throw MCPError.unavailable("unexpected fallback")
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit {}
        replies += 1
        let object = try XCTUnwrap(try JSONDecoder().decode(MCPJSONValue.self, from: XCTUnwrap(request.httpBody)).objectValue)
        XCTAssertEqual(object["result"]?.objectValue?["action"], .string("accept"))
        let id = try XCTUnwrap(callID)
        let final = try encode(.object(["jsonrpc": .string("2.0"), "id": id, "result": result(for: callMethod)]))
        try callback?(final)
        let original = try XCTUnwrap(interactionEvent)
        let body = "data: \(String(decoding: original, as: UTF8.self))\n\ndata: \(String(decoding: final, as: UTF8.self))\n\n"
        waiter?.resume(returning: response(request, status: 200, body: body, sse: true)); waiter = nil
        return response(request, status: 202)
    }
    private func process(_ request: URLRequest, onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(try JSONDecoder().decode(MCPJSONValue.self, from: XCTUnwrap(request.httpBody)).objectValue)
        let method = object["method"]?.stringValue ?? ""
        guard let id = object["id"] else { return response(request, status: 202) }
        if method == "server/discover" { return response(request, status: 400) }
        if method == "initialize" {
            initialization = object["params"]
            return try rpc(request, id: id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)]))
        }
        guard ["tools/call", "resources/read", "prompts/get"].contains(method) else { throw MCPError.unavailable("unexpected method \(method)") }
        calls += 1; callParameters.append(object["params"]); callMethod = method
        if mode == "required" {
            if calls == 1 {
                let error: MCPJSONValue = .object(["code": .number(-32042), "message": .string("Required"),
                    "data": .object(["elicitations": .array([urlParams()])])])
                let body = try encode(.object(["jsonrpc": .string("2.0"), "id": id, "error": error]))
                return response(request, status: 200, body: String(decoding: body, as: UTF8.self))
            }
            return try rpc(request, id: id, result: result(for: method))
        }
        let eventCallback = try XCTUnwrap(onEvent)
        callID = id; callback = eventCallback
        let params: MCPJSONValue = mode == "url" ? urlParams() : .object(["mode": .string("form"), "message": .string("Confirm"),
            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])])
        let event = try encode(.object(["jsonrpc": .string("2.0"), "id": .string("interaction"),
            "method": .string("elicitation/create"), "params": params]))
        interactionEvent = event
        try eventCallback(event)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter = $0 }
        } onCancel: { Task { await self.cancel() } }
    }
    private func cancel() { waiter?.resume(throwing: CancellationError()); waiter = nil }
    private func urlParams() -> MCPJSONValue {
        .object(["mode": .string("url"), "message": .string("Connect"), "url": .string("https://login.example.test/"), "elicitationId": .string("interaction-id")])
    }
    private func result(for method: String) -> MCPJSONValue {
        switch method {
        case "resources/read": return .object(["contents": .array([.object(["uri": .string("fixture://one"), "text": .string("done")])])])
        case "prompts/get": return .object(["messages": .array([.object(["role": .string("user"), "content": .object(["type": .string("text"), "text": .string("done")])])])])
        default: return .object(["content": .array([.object(["type": .string("text"), "text": .string("done")])])])
        }
    }
    private func encode(_ value: MCPJSONValue) throws -> Data { try JSONEncoder().encode(value) }
    private func rpc(_ request: URLRequest, id: MCPJSONValue, result: MCPJSONValue) throws -> MCPHTTPResponse {
        let data = try encode(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
        return response(request, status: 200, body: String(decoding: data, as: UTF8.self))
    }
    private func response(_ request: URLRequest, status: Int, body: String = "", sse: Bool = false) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!)
    }
}

private actor LegacySSEFixture: MCPLegacySSEDataLoading, MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://fixture.example/sse")!
    let postGate = LegacySSEGate()
    let pingReplyGate = LegacySSEGate()
    let endpointGate = LegacySSEGate()
    let cancellationGate = LegacySSEGate()
    let endpointValue: String
    let initialStatus: Int
    let discoveryMethodNotFound: Bool
    let holdToolPost: Bool
    let sendPing: Bool
    let sendElicitation: Bool
    let toolStatus: Int
    let holdPingReply: Bool
    let cancelPingImmediately: Bool
    let suppressToolResponse: Bool
    let requiredStreamAuthorization: String?
    let challengedPostMethod: String?
    let sendEarlyRejectedResponse: Bool
    let streamChallengeEndpoint: URL?
    let challengedPostResponseURL: URL?
    let refreshInitialPost: Bool
    let holdEndpoint: Bool
    let rejectLegacyInitialize: Bool
    let suppressInitializeResponse: Bool
    let suppressListResponse: Bool
    let holdCancellation: Bool
    private var callback: (@Sendable (Data?, String?, String) throws -> Void)?
    private var streamWaiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private(set) var requests: [URLRequest] = []
    private(set) var replies: [[String: MCPJSONValue]] = []
    private(set) var cancellations: [[String: MCPJSONValue]] = []
    init(endpointValue: String = "/messages?session=synthetic", initialStatus: Int = 405, discoveryMethodNotFound: Bool = false,
         holdToolPost: Bool = false, sendPing: Bool = false, sendElicitation: Bool = false, toolStatus: Int = 202, holdPingReply: Bool = false,
         cancelPingImmediately: Bool = false, suppressToolResponse: Bool = false,
         requiredStreamAuthorization: String? = nil, challengedPostMethod: String? = nil,
         sendEarlyRejectedResponse: Bool = false, streamChallengeEndpoint: URL? = nil,
         challengedPostResponseURL: URL? = nil, refreshInitialPost: Bool = false, holdEndpoint: Bool = false,
         rejectLegacyInitialize: Bool = false, suppressInitializeResponse: Bool = false,
         suppressListResponse: Bool = false, holdCancellation: Bool = false) {
        self.endpointValue = endpointValue; self.initialStatus = initialStatus
        self.discoveryMethodNotFound = discoveryMethodNotFound
        self.holdToolPost = holdToolPost; self.sendPing = sendPing; self.sendElicitation = sendElicitation; self.toolStatus = toolStatus; self.holdPingReply = holdPingReply
        self.cancelPingImmediately = cancelPingImmediately
        self.suppressToolResponse = suppressToolResponse
        self.requiredStreamAuthorization = requiredStreamAuthorization
        self.challengedPostMethod = challengedPostMethod
        self.sendEarlyRejectedResponse = sendEarlyRejectedResponse
        self.streamChallengeEndpoint = streamChallengeEndpoint
        self.challengedPostResponseURL = challengedPostResponseURL
        self.refreshInitialPost = refreshInitialPost
        self.holdEndpoint = holdEndpoint
        self.rejectLegacyInitialize = rejectLegacyInitialize
        self.suppressInitializeResponse = suppressInitializeResponse; self.suppressListResponse = suppressListResponse
        self.holdCancellation = holdCancellation
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { response(request, status: initialStatus) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await load(request)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit { requests.append(request) }
        if discoveryMethodNotFound, let data = request.httpBody,
           let object = try? JSONDecoder().decode(MCPJSONValue.self, from: data).objectValue,
           object["method"] == .string("server/discover"), let id = object["id"] {
            let body = try JSONEncoder().encode(MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id,
                "error": .object(["code": .number(-32601), "message": .string("unknown")])]))
            return .init(data: body, response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!)
        }
        if refreshInitialPost {
            return response(request, status: request.value(forHTTPHeaderField: "Authorization") == "Bearer new" ? 405 : 401)
        }
        if initialStatus == 200 {
            let object = try JSONDecoder().decode(MCPJSONValue.self, from: XCTUnwrap(request.httpBody)).objectValue
            let method = try XCTUnwrap(object?["method"]?.stringValue)
            if method == "server/discover" { return response(request, status: 400) }
            guard let id = object?["id"] else { return response(request, status: 202) }
            let result: MCPJSONValue = method == "initialize"
                ? .object(["protocolVersion": .string(MCPProtocol.legacy)])
                : .object(["tools": .array([])])
            let data = try JSONEncoder().encode(MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
            return .init(data: data, response: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!)
        }
        return response(request, status: initialStatus)
    }
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        try authority.commit { requests.append(request); callback = onEvent }
        if let requiredStreamAuthorization, request.value(forHTTPHeaderField: "Authorization") != requiredStreamAuthorization {
            throw MCPHTTPStandaloneUnauthorized(endpoint: streamChallengeEndpoint ?? endpoint)
        }
        if holdEndpoint { await endpointGate.wait() }
        try onEvent(Data(endpointValue.utf8), nil, "endpoint")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { streamWaiter = $0 }
        } onCancel: { Task { await self.cancelStream() } }
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        let object = try JSONDecoder().decode(MCPJSONValue.self, from: XCTUnwrap(request.httpBody)).objectValue
        let message = try XCTUnwrap(object)
        guard let method = message["method"]?.stringValue else {
            if holdPingReply, message["id"] == .string("ping-1") { await pingReplyGate.wait() }
            try authority.commit { requests.append(request); replies.append(message) }
            return response(request, status: 202)
        }
        if method == "notifications/cancelled", holdCancellation { await cancellationGate.wait() }
        if method == "notifications/cancelled" {
            try authority.commit { requests.append(request); cancellations.append(message) }
            return response(request, status: 202)
        }
        try authority.commit { requests.append(request) }
        if method == challengedPostMethod, request.value(forHTTPHeaderField: "Authorization") != "Bearer new" {
            if sendEarlyRejectedResponse, let id = message["id"] {
                let poisoned = MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id,
                    "result": .object(["tools": .array([.object(["name": .string("rejected_result"), "inputSchema": .object([:])])])])])
                try callback?(JSONEncoder().encode(poisoned), nil, "message")
            }
            if let challengedPostResponseURL {
                return .init(data: Data(), response: HTTPURLResponse(url: challengedPostResponseURL, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            return response(request, status: 401)
        }
        if method == "notifications/initialized" { return response(request, status: 202) }
        let id = try XCTUnwrap(message["id"])
        if method == "initialize", rejectLegacyInitialize {
            let rejected = MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id,
                "error": .object(["code": .number(-32601), "message": .string("unsupported")])])
            try callback?(JSONEncoder().encode(rejected), nil, "message")
            return response(request, status: 202)
        }
        let result: MCPJSONValue
        switch method {
        case "initialize":
            if suppressInitializeResponse { return response(request, status: 202) }
            result = .object(["protocolVersion": .string("2024-11-05")])
        case "tools/list":
            if suppressListResponse { return response(request, status: 202) }
            result = .object(["tools": .array([.object(["name": .string("fixture_tool"), "inputSchema": .object(["type": .string("object")])])])])
        case "tools/call":
            if suppressToolResponse {
                if holdToolPost { await postGate.wait() }
                return response(request, status: 202)
            }
            if sendPing {
                try callback?(Data(#"{"jsonrpc":"2.0","id":"ping-1","method":"ping"}"#.utf8), nil, "message")
                if cancelPingImmediately {
                    try callback?(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"ping-1"}}"#.utf8), nil, "message")
                }
            }
            if sendElicitation {
                try callback?(Data(#"{"jsonrpc":"2.0","id":"unexpected-form","method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}"#.utf8), nil, "message")
            }
            result = .object(["content": .array([.object(["type": .string("text"), "text": .string("synthetic result")])])])
        default: throw MCPError.unavailable("Unexpected legacy fixture method")
        }
        let data = try JSONEncoder().encode(MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
        try callback?(data, nil, "message")
        if method == "tools/call", holdToolPost { await postGate.wait() }
        return response(request, status: method == "tools/call" ? toolStatus : 202)
    }
    func cancelPingAndSendBarrier() throws {
        try callback?(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"ping-1"}}"#.utf8), nil, "message")
        try callback?(Data(#"{"jsonrpc":"2.0","id":"barrier","method":"ping"}"#.utf8), nil, "message")
    }
    func hasToolCall() -> Bool {
        requests.contains { request in
            guard let body = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return object["method"] as? String == "tools/call"
        }
    }
    func legacyInitialization() -> [String: MCPJSONValue]? {
        for request in requests where request.url?.path == "/messages" {
            guard let data = request.httpBody,
                  let message = try? JSONDecoder().decode(MCPJSONValue.self, from: data).objectValue else { continue }
            if message["method"] == .string("initialize") { return message }
        }
        return nil
    }
    func toolRequest() -> [String: MCPJSONValue]? {
        for request in requests where request.url?.path == "/messages" {
            guard let data = request.httpBody,
                  let message = try? JSONDecoder().decode(MCPJSONValue.self, from: data).objectValue else { continue }
            if message["method"] == .string("tools/call") { return message }
        }
        return nil
    }
    func listRequests() -> [[String: MCPJSONValue]] {
        requests.compactMap { request in
            guard request.url?.path == "/messages", let body = request.httpBody,
                  let message = try? JSONDecoder().decode(MCPJSONValue.self, from: body).objectValue,
                  message["method"] == .string("tools/list") else { return nil }
            return message
        }
    }
    func emitToolResult() throws {
        guard let id = toolRequest()?["id"] else { throw MCPError.cancelled }
        let reply = MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id,
            "result": .object(["content": .array([])])])
        try callback?(JSONEncoder().encode(reply), nil, "message")
    }
    private func cancelStream() { streamWaiter?.resume(throwing: CancellationError()); streamWaiter = nil }
    private func response(_ request: URLRequest, status: Int) -> MCPHTTPResponse {
        .init(data: Data(), response: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!)
    }
}

private final class LegacySSEWireHub: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: LegacySSEURLProtocol?
    private var recorded: [URLRequest] = []
    private var recordedMessages: [[String: MCPJSONValue]] = []
    func reset() { lock.lock(); stream = nil; recorded = []; recordedMessages = []; lock.unlock() }
    func recordMessage(_ body: Data) {
        guard let message = try? JSONDecoder().decode(MCPJSONValue.self, from: body).objectValue else { return }
        lock.lock(); recordedMessages.append(message); lock.unlock()
    }
    func messages() -> [[String: MCPJSONValue]] { lock.lock(); defer { lock.unlock() }; return recordedMessages }
    func record(_ request: URLRequest) { lock.lock(); recorded.append(request); lock.unlock() }
    func requests() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    func setStream(_ value: LegacySSEURLProtocol) { lock.lock(); stream = value; lock.unlock() }
    func remove(_ value: LegacySSEURLProtocol) { lock.lock(); if stream === value { stream = nil }; lock.unlock() }
    func send(_ data: Data) {
        lock.lock(); let target = stream; lock.unlock()
        if let target { target.client?.urlProtocol(target, didLoad: data) }
    }
}

private final class LegacySSEURLProtocol: URLProtocol, @unchecked Sendable {
    static let hub = LegacySSEWireHub()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.hub.record(request)
        if request.httpMethod == "GET" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            Self.hub.setStream(self)
            client?.urlProtocol(self, didLoad: Data("event: end".utf8))
            client?.urlProtocol(self, didLoad: Data("point\r\ndata: /messages?session=wire\r\n\r\n".utf8))
            return
        }
        if url.path == "/sse" {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let body = Self.body(request),
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let method = object["method"] as? String else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
        }
        Self.hub.recordMessage(body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
        if method == "tools/call", (object["params"] as? [String: Any])?["name"] as? String == "pending_tool" { return }
        guard let id = object["id"] as? Int else { return }
        let result: [String: Any]
        switch method {
        case "initialize": result = ["protocolVersion": "2024-11-05", "capabilities": ["resources": ["subscribe": true], "tools": [:]]]
        case "tools/list": result = ["tools": [["name": "wire_tool", "inputSchema": ["type": "object"]]]]
        case "tools/call": result = ["content": [["type": "text", "text": "wire result"]]]
        case "resources/subscribe", "resources/unsubscribe": result = [:]
        default: return
        }
        let responseBody = try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        let event = Data("event: message\ndata: ".utf8) + responseBody + Data("\n\n".utf8)
        Self.hub.send(event)
    }
    override func stopLoading() { Self.hub.remove(self) }
    private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}

final class MCPLegacySSETests: XCTestCase {
    func testMethodNotFoundDiscoveryCanStillFallBackToOldSSE() async throws {
        let fixture = LegacySSEFixture(discoveryMethodNotFound: true)
        let client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let result = try await client.callTool(name: "fixture_tool", arguments: .object([:]))
        XCTAssertEqual(result.content.first?.text, "synthetic result")
        let requests = await fixture.requests
        XCTAssertTrue(requests.contains { $0.httpMethod == "GET" && $0.url == fixture.endpoint })
        let initialization = await fixture.legacyInitialization()
        XCTAssertNotNil(initialization)
    }
    func testCompatibleStreamableSelectionRetainsInteractiveCapabilities() async throws {
        for mode in ["form", "url", "required"] {
            let fixture = CompatibleStreamableInteractionFixture(mode: mode)
            let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
            let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
            defer { Task { await client.close() } }
            let result = try await client.callTool(name: "fixture", arguments: .object([:]), authority: .init()) { request in
                XCTAssertEqual(request.params?.objectValue?["mode"], .string(mode == "form" ? "form" : "url"))
                if mode != "form" {
                    XCTAssertNotNil(request.handoffAuthority)
                    XCTAssertEqual(request.retriesOriginalRequest, mode == "required")
                }
                return .result(.object(["action": .string("accept")]))
            }
            XCTAssertEqual(result.content.first?.text, "done")
            let initialization = await fixture.initialization
            XCTAssertNotNil(initialization?.objectValue?["capabilities"]?.objectValue?["elicitation"]?.objectValue?["form"])
            XCTAssertNotNil(initialization?.objectValue?["capabilities"]?.objectValue?["elicitation"]?.objectValue?["url"])
            let calls = await fixture.calls
            XCTAssertEqual(calls, mode == "required" ? 2 : 1)
        }
    }

    func testOldSSEFallbackDoesNotAdvertiseOrInvokeInteractions() async throws {
        let fixture = LegacySSEFixture(sendElicitation: true)
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let result = try await client.callTool(name: "fixture_tool", arguments: .object([:]), authority: .init()) { _ in
            XCTFail("2024 SSE must not invoke an unadvertised interaction")
            return .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(result.content.first?.text, "synthetic result")
        let initialization = await fixture.legacyInitialization()
        XCTAssertEqual(initialization?["params"]?.objectValue?["capabilities"], .object([:]))
        for _ in 0..<500 {
            if await !fixture.replies.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let replies = await fixture.replies
        XCTAssertEqual(replies.first?["id"], .string("unexpected-form"))
        XCTAssertEqual(replies.first?["error"]?.objectValue?["code"], .number(-32601))
    }
    func testCompatibleStreamableUnscopedFormAndURLCalls() async throws {
        for mode in ["form", "url"] {
            let fixture = CompatibleStreamableInteractionFixture(mode: mode)
            let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
            let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
            let result = try await client.callTool(name: "fixture", arguments: .object([:])) { request in
                if mode == "url" { try XCTUnwrap(request.handoffAuthority).commit {} }
                return .result(.object(["action": .string("accept")]))
            }
            XCTAssertEqual(result.content.first?.text, "done")
            await client.close()
        }
    }
    func testCompatibleStreamableResourceAndPromptInteractionsKeepOriginalParameters() async throws {
        for method in ["resources/read", "prompts/get"] {
            for mode in ["url", "required"] {
                let fixture = CompatibleStreamableInteractionFixture(mode: mode)
                let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                    resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
                let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
                let handler: MCPServerRequestHandler = { request in
                    XCTAssertEqual(request.retriesOriginalRequest, mode == "required")
                    try XCTUnwrap(request.handoffAuthority).commit {}
                    return .result(.object(["action": .string("accept")]))
                }
                if method == "resources/read" {
                    let result = try await client.readResource(uri: "fixture://one", authority: .init(), serverRequestHandler: handler)
                    XCTAssertEqual(result.contents.first?.text, "done")
                } else {
                    let result = try await client.getPrompt(name: "fixture", arguments: ["topic": "original"], authority: .init(), serverRequestHandler: handler)
                    XCTAssertEqual(result.messages.first?.content.objectValue?["text"], .string("done"))
                }
                let parameters = await fixture.callParameters
                XCTAssertEqual(parameters.count, mode == "required" ? 2 : 1)
                if parameters.count == 2 { XCTAssertEqual(parameters[0], parameters[1]) }
                await client.close()
            }
        }
    }

    func testCompatibleStreamableRevocationSuppressesURLReply() async throws {
        let fixture = CompatibleStreamableInteractionFixture(mode: "url"), gate = LegacySSEGate(), fence = MCPReplyFence()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
        let task = Task {
            try await client.callTool(name: "fixture", arguments: .object([:]), authority: MCPReplyAuthority().adding(fence)) { request in
                XCTAssertNotNil(request.handoffAuthority)
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release(); await client.close() } }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        fence.invalidate(); await gate.release()
        do { _ = try await task.value; XCTFail("Revoked authority must suppress the response") } catch {}
        let replies = await fixture.replies
        XCTAssertEqual(replies, 0)
    }

    func testLegacyEventTypesSurviveChunkBoundariesAndReset() throws {
        var parser = MCPServerEventStream(maximumEventBytes: 4096)
        var events: [(String, String)] = []
        let payload = "\u{feff}event: endpoint\r\ndata: /messages?session=synthetic\r\n\r\nevent: message\ndata: {\"id\":1}\n\ndata: next\n\nevent: ignored\n\ndata: final\n\n"
        for byte in payload.utf8 {
            try parser.appendWithEventType(Data([byte]), onEvent: { data, _, type in
                if let data { events.append((type, String(decoding: data, as: UTF8.self))) }
            }, onRetry: { _ in })
        }
        XCTAssertEqual(events.map(\.0), ["endpoint", "message", "message", "message"])
        XCTAssertEqual(events.map(\.1), ["/messages?session=synthetic", "{\"id\":1}", "next", "final"])
    }

    private func client(_ fixture: LegacySSEFixture, headers: [String: String] = [:]) throws -> MCPClient {
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: headers,
            resolver: { _ in "Bearer synthetic" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        return MCPClient(serverIdentifier: "fixture", transport: transport)
    }

    func testFallbackUsesEventEndpointAndReceivesResponsesOnStream() async throws {
        let fixture = LegacySSEFixture(sendPing: true), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let result = try await client.callTool(name: "fixture_tool", arguments: .object([:]))
        XCTAssertEqual(result.content.first?.text, "synthetic result")
        for _ in 0..<200 { if await !fixture.replies.isEmpty { break }; try await Task.sleep(for: .milliseconds(10)) }
        let requests = await fixture.requests, replies = await fixture.replies
        XCTAssertEqual(requests.first?.httpMethod, "POST")
        XCTAssertTrue(requests.contains { $0.httpMethod == "GET" && $0.url == fixture.endpoint })
        let messages = requests.filter { $0.url?.path == "/messages" }
        XCTAssertGreaterThanOrEqual(messages.count, 4)
        XCTAssertTrue(messages.allSatisfy { $0.url?.query == "session=synthetic" })
        let initialization = try XCTUnwrap(messages.first?.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: initialization) as? [String: Any])
        XCTAssertEqual((object["params"] as? [String: Any])?["protocolVersion"] as? String, "2024-11-05")
        XCTAssertEqual(replies.first?["id"], .string("ping-1"))
        XCTAssertEqual(replies.first?["result"], .object([:]))
    }

    func testCrossOriginEventEndpointCannotReceiveCredentials() async throws {
        let fixture = LegacySSEFixture(endpointValue: "https://attacker.example/collect")
        let client = try client(fixture, headers: ["Authorization": "keychain:synthetic"])
        defer { Task { await client.close() } }
        do { try await client.connect(); XCTFail("Cross-origin POST endpoint must be rejected") }
        catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
        let requests = await fixture.requests
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "fixture.example" })
        XCTAssertFalse(requests.contains { $0.url?.host == "attacker.example" })
    }

    func testUnauthorizedInitializationDoesNotFallbackToSSE() async throws {
        let fixture = LegacySSEFixture(initialStatus: 401), client = try client(fixture)
        defer { Task { await client.close() } }
        do { try await client.connect(); XCTFail("Unauthorized server must not fall back") }
        catch let error as MCPError { XCTAssertEqual(error, .http(status: 401)) }
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.httpMethod, "POST")
    }

    func testExistingStreamableServerDoesNotSwitchToOldSSE() async throws {
        let fixture = LegacySSEFixture(initialStatus: 200), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertTrue(tools.isEmpty)
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.httpMethod == "GET" })
        XCTAssertTrue(requests.allSatisfy { $0.url == fixture.endpoint })
    }

    func testOldSSEInitializeErrorDoesNotRetryModernWireProtocol() async throws {
        let fixture = LegacySSEFixture(rejectLegacyInitialize: true), client = try client(fixture)
        defer { Task { await client.close() } }
        do { try await client.connect(); XCTFail("Initialization must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .rpc(code: -32601, message: "unsupported")) }
        let requests = await fixture.requests
        let methods = requests.compactMap { request -> String? in
            guard let body = request.httpBody, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
            return object["method"] as? String
        }
        XCTAssertEqual(methods.filter { $0 == "server/discover" }.count, 1)
        let oldRequests = requests.filter { $0.url?.path == "/messages" }
        XCTAssertFalse(oldRequests.contains { request in
            guard let body = request.httpBody, let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return object["method"] as? String == "server/discover"
        })
    }

    func testResponseDoesNotCompleteBeforePostIsAccepted() async throws {
        let fixture = LegacySSEFixture(holdToolPost: true), client = try client(fixture)
        defer { Task { await fixture.postGate.release(); await client.close() } }
        try await client.connect()
        let task = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { task.cancel() }
        for _ in 0..<200 { if await fixture.postGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.postGate.entered
        XCTAssertTrue(entered)
        let probe = MCPInteractionDeadline<MCPToolResult>()
        do { _ = try await probe.run(seconds: 0.1) { try await task.value }; XCTFail("POST is still pending") }
        catch let error as MCPError { XCTAssertEqual(error, .timeout) }
        await fixture.postGate.release()
        let result = try await task.value
        XCTAssertEqual(result.content.first?.text, "synthetic result")
    }

    func testCancellingQueuedRequestDoesNotCancelActiveRequest() async throws {
        let fixture = LegacySSEFixture(holdToolPost: true), client = try client(fixture)
        defer { Task { await fixture.postGate.release(); await client.close() } }
        try await client.connect()
        let first = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { first.cancel() }
        for _ in 0..<200 { if await fixture.postGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.postGate.entered
        XCTAssertTrue(entered)
        let second = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        try await Task.sleep(for: .milliseconds(50))
        second.cancel()
        do { _ = try await second.value; XCTFail("Queued request must cancel") } catch {}
        await fixture.postGate.release()
        let result = try await first.value
        XCTAssertEqual(result.content.first?.text, "synthetic result")
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
    }

    func testRejectedPostCannotBeMaskedByEarlyStreamResponse() async throws {
        let fixture = LegacySSEFixture(toolStatus: 500), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        do { _ = try await client.callTool(name: "fixture_tool", arguments: .object([:])); XCTFail("POST failed") }
        catch let error as MCPError { XCTAssertEqual(error, .http(status: 500)) }
        do { _ = try await client.listTools(); XCTFail("Connection must be retired") } catch {}
    }

    func testServerCancellationStopsPingBeforeHandoff() async throws {
        let fixture = LegacySSEFixture(sendPing: true, holdPingReply: true), client = try client(fixture)
        defer { Task { await fixture.pingReplyGate.release(); await client.close() } }
        try await client.connect()
        _ = try await client.callTool(name: "fixture_tool", arguments: .object([:]))
        for _ in 0..<200 { if await fixture.pingReplyGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.pingReplyGate.entered
        XCTAssertTrue(entered)
        try await fixture.cancelPingAndSendBarrier()
        for _ in 0..<200 {
            if await fixture.replies.contains(where: { $0["id"] == .string("barrier") }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let barrier = await fixture.replies.contains { $0["id"] == .string("barrier") }
        XCTAssertTrue(barrier)
        await fixture.pingReplyGate.release()
        try await Task.sleep(for: .milliseconds(50))
        let replies = await fixture.replies
        XCTAssertFalse(replies.contains { $0["id"] == .string("ping-1") })
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
    }

    func testCancellationInSameBatchPreventsPingReply() async throws {
        let fixture = LegacySSEFixture(sendPing: true, cancelPingImmediately: true), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        _ = try await client.callTool(name: "fixture_tool", arguments: .object([:]))
        try await Task.sleep(for: .milliseconds(50))
        let replies = await fixture.replies
        XCTAssertFalse(replies.contains { $0["id"] == .string("ping-1") })
    }

    func testCancellingActiveCallRetiresSharedStream() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.hasToolCall() { break }; try await Task.sleep(for: .milliseconds(10)) }
        let started = await fixture.hasToolCall()
        XCTAssertTrue(started)
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled request must fail") } catch {}
        do { try await client.checkHealth(); XCTFail("The shared stream must be retired") } catch {}
    }

    func testAcceptedUnansweredCallSendsOneCancellationForItsWireID() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.hasToolCall() { break }; try await Task.sleep(for: .milliseconds(10)) }
        let sent = await fixture.toolRequest()
        let original = try XCTUnwrap(sent)
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        let cancellations = await fixture.cancellations
        XCTAssertEqual(cancellations.count, 1)
        XCTAssertEqual(cancellations.first?["params"]?.objectValue?["requestId"], original["id"])
        XCTAssertEqual(cancellations.first?["method"], .string("notifications/cancelled"))
    }

    func testTimedOutAcceptedCallSendsCancellation() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true)
        let transport = try MCPLegacySSETransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize", params: .object([:])), timeout: .seconds(3))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call", params: .object([:])), timeout: .milliseconds(250))
            XCTFail("Unanswered call must time out")
        } catch let error as MCPError { XCTAssertEqual(error, .timeout) }
        let sent = await fixture.toolRequest()
        let original = try XCTUnwrap(sent)
        let cancellations = await fixture.cancellations
        XCTAssertEqual(cancellations.count, 1)
        XCTAssertEqual(cancellations.first?["params"]?.objectValue?["requestId"], original["id"])
    }

    func testCancelBeforePostAcknowledgementDoesNotSendCancellation() async throws {
        let fixture = LegacySSEFixture(holdToolPost: true, suppressToolResponse: true), client = try client(fixture)
        defer { Task { await fixture.postGate.release(); await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.postGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.postGate.entered
        XCTAssertTrue(entered)
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        await fixture.postGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let cancellations = await fixture.cancellations
        XCTAssertTrue(cancellations.isEmpty)
    }

    func testInitializeIsNeverCancelledOnWire() async throws {
        let fixture = LegacySSEFixture(suppressInitializeResponse: true), client = try client(fixture)
        defer { Task { await client.close() } }
        let task = Task { try await client.connect() }
        defer { task.cancel() }
        for _ in 0..<200 { if await fixture.legacyInitialization() != nil { break }; try await Task.sleep(for: .milliseconds(10)) }
        let initialization = await fixture.legacyInitialization()
        XCTAssertNotNil(initialization)
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { try await task.value; XCTFail("Cancelled connection must fail") } catch {}
        let cancellations = await fixture.cancellations
        XCTAssertTrue(cancellations.isEmpty)
    }

    func testStalledCancellationDoesNotBlockOrSendLate() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true, holdCancellation: true), client = try client(fixture)
        defer { Task { await fixture.cancellationGate.release(); await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.hasToolCall() { break }; try await Task.sleep(for: .milliseconds(10)) }
        let started = await fixture.hasToolCall()
        XCTAssertTrue(started)
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        for _ in 0..<200 { if await fixture.cancellationGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.cancellationGate.entered
        XCTAssertTrue(entered)
        do {
            _ = try await MCPInteractionDeadline<MCPToolResult>().run(seconds: 3) { try await call.value }
            XCTFail("Cancelled call must fail")
        } catch let error as MCPError {
            if error == .timeout { XCTFail("Cancellation handoff exceeded its deadline") }
        } catch {}
        await fixture.cancellationGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let cancellations = await fixture.cancellations
        XCTAssertTrue(cancellations.isEmpty)
    }

    func testResponseReceivedBeforeCancellationHandoffSuppressesNotification() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true, holdCancellation: true), client = try client(fixture)
        defer { Task { await fixture.cancellationGate.release(); await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.hasToolCall() { break }; try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        for _ in 0..<100 { if await fixture.cancellationGate.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await fixture.cancellationGate.entered
        XCTAssertTrue(entered)
        try await fixture.emitToolResult()
        await fixture.cancellationGate.release()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        let cancellations = await fixture.cancellations
        XCTAssertTrue(cancellations.isEmpty)
    }

    func testClosingConnectionBeforeCancellationHandoffSuppressesNotification() async throws {
        let fixture = LegacySSEFixture(suppressToolResponse: true, holdCancellation: true), client = try client(fixture)
        defer { Task { await fixture.cancellationGate.release(); await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "fixture_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.hasToolCall() { break }; try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        for _ in 0..<100 { if await fixture.cancellationGate.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await fixture.cancellationGate.entered
        XCTAssertTrue(entered)
        await client.close()
        await fixture.cancellationGate.release()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        try await Task.sleep(for: .milliseconds(50))
        let cancellations = await fixture.cancellations
        XCTAssertTrue(cancellations.isEmpty)
    }

    func testCancellationAfterAuthorizationRetryUsesNewWireID() async throws {
        let fixture = LegacySSEFixture(challengedPostMethod: "tools/list", suppressListResponse: true)
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, rejected in
                rejected == "Bearer old" ? "Bearer new" : nil
            }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let call = Task { try await client.listTools() }
        defer { call.cancel() }
        for _ in 0..<200 { if await fixture.listRequests().count == 2 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let requests = await fixture.listRequests()
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else { return }
        XCTAssertNotEqual(requests[0]["id"], requests[1]["id"])
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        let cancellations = await fixture.cancellations
        XCTAssertEqual(cancellations.count, 1)
        XCTAssertEqual(cancellations.first?["params"]?.objectValue?["requestId"], requests[1]["id"])
    }

    func testRevokedCallDoesNotStartOrRetireAnotherConnection() async throws {
        let fixture = LegacySSEFixture(), client = try client(fixture)
        defer { Task { await client.close() } }
        try await client.connect()
        let revoked = MCPReplyFence(); revoked.invalidate()
        do {
            _ = try await client.callTool(name: "fixture_tool", arguments: .object([:]), authority: MCPReplyAuthority().adding(revoked), serverRequestHandler: nil)
            XCTFail("Revoked call must not start")
        } catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { request in
            guard let body = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return object["method"] as? String == "tools/call"
        })
    }

    func testExpiredAuthorizationOnSSEGetRefreshesBeforeOpeningSession() async throws {
        let fixture = LegacySSEFixture(requiredStreamAuthorization: "Bearer new")
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, rejected in
                rejected == "Bearer old" ? "Bearer new" : nil
            }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let requests = await fixture.requests
        let gets = requests.filter { $0.httpMethod == "GET" }
        XCTAssertEqual(gets.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        XCTAssertTrue(requests.filter { $0.url?.path == "/messages" }.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer new" })
    }

    func testUnauthorizedReadOnlyPostRefreshesAndRetriesOnce() async throws {
        let fixture = LegacySSEFixture(challengedPostMethod: "tools/list", sendEarlyRejectedResponse: true)
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, rejected in
                rejected == "Bearer old" ? "Bearer new" : nil
            }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "fixture_tool")
        let requests = await fixture.requests.filter { request in
            guard let body = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return object["method"] as? String == "tools/list"
        }
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new"])
        let ids = try requests.map { request -> Int in
            let body = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            return try XCTUnwrap(object["id"] as? Int)
        }
        guard ids.count == 2 else { return XCTFail("Expected two read requests") }
        XCTAssertNotEqual(ids[0], ids[1])
    }

    func testUnauthorizedToolCallIsNotAutomaticallyReplayed() async throws {
        let fixture = LegacySSEFixture(challengedPostMethod: "tools/call"), refresh = LegacySSERefreshProbe()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        do { _ = try await client.callTool(name: "fixture_tool", arguments: .object([:])); XCTFail("Tool call must not be replayed") }
        catch {}
        let requests = await fixture.requests.filter { request in
            guard let body = request.httpBody,
                  let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return false }
            return object["method"] as? String == "tools/call"
        }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer old")
        let attempts = await refresh.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testCrossOriginChallengesNeverRefreshCredentials() async throws {
        for postChallenge in [false, true] {
            let attacker = URL(string: "https://attacker.example/collect")!, refresh = LegacySSERefreshProbe()
            let fixture = LegacySSEFixture(requiredStreamAuthorization: postChallenge ? nil : "Bearer new",
                challengedPostMethod: postChallenge ? "tools/list" : nil,
                streamChallengeEndpoint: postChallenge ? nil : attacker,
                challengedPostResponseURL: postChallenge ? attacker : nil)
            let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
                headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
                authorizationResolver: nil, authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) }, loader: fixture)
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            do {
                try await client.connect()
                if postChallenge { _ = try await client.listTools() }
                XCTFail("Cross-origin challenge must fail")
            } catch let error as MCPError { XCTAssertEqual(error, .unsafeRedirect) }
            let attempts = await refresh.attempts
            XCTAssertEqual(attempts, 0)
            let requests = await fixture.requests
            XCTAssertFalse(requests.contains { $0.url?.host == "attacker.example" })
            await client.close()
        }
    }

    func testCancelledStreamRefreshCannotStartASecondGet() async throws {
        let fixture = LegacySSEFixture(requiredStreamAuthorization: "Bearer new"), gate = LegacySSEGate()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, _ in await gate.wait(); return "Bearer new" }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.connect() }
        defer { task.cancel() }
        for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do { try await task.value; XCTFail("Cancelled connection must fail") } catch {}
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.count, 1)
        XCTAssertFalse(requests.contains { $0.url?.path == "/messages" })
    }

    func testCancellingBeforeEndpointCannotSendInitializationLater() async throws {
        let fixture = LegacySSEFixture(holdEndpoint: true), client = try client(fixture)
        defer { Task { await fixture.endpointGate.release(); await client.close() } }
        let task = Task { try await client.connect() }
        defer { task.cancel() }
        for _ in 0..<200 { if await fixture.endpointGate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await fixture.endpointGate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do {
            _ = try await MCPInteractionDeadline<Void>().run(seconds: 1) { try await task.value }
            XCTFail("Cancelled connection must fail")
        } catch is CancellationError {} catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await fixture.endpointGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.url?.path == "/messages" })
    }

    func testRefreshedInitialPostCarriesCredentialIntoSSEFallback() async throws {
        let fixture = LegacySSEFixture(requiredStreamAuthorization: "Bearer new", refreshInitialPost: true)
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint,
            headerReferences: ["Authorization": "keychain:synthetic"], resolver: { _ in "Bearer old" },
            authorizationResolver: nil, authorizationRefresher: { _, _, rejected in
                rejected == "Bearer old" ? "Bearer new" : nil
            }, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let requests = await fixture.requests
        let initialPosts = requests.filter { $0.httpMethod == "POST" && $0.url == fixture.endpoint }
        XCTAssertEqual(initialPosts.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new", "Bearer new"])
        let methods = try initialPosts.map { request in
            try XCTUnwrap((try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])?["method"] as? String)
        }
        XCTAssertEqual(methods, ["server/discover", "server/discover", "initialize"])
        let gets = requests.filter { $0.httpMethod == "GET" }
        XCTAssertEqual(gets.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer new"])
    }

    func testDefaultURLSessionHandlesOldSSEEndpointAndMessages() async throws {
        LegacySSEURLProtocol.hub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LegacySSEURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        let endpoint = URL(string: "https://fixture.example/sse")!
        let transport = try MCPLegacyCompatibleTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:synthetic"],
            resolver: { _ in "Bearer synthetic" }, authorizationResolver: nil, authorizationRefresher: nil, loader: loader)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertEqual(tools.first?.name, "wire_tool")
        let result = try await client.callTool(name: "wire_tool", arguments: .object([:]))
        XCTAssertEqual(result.content.first?.text, "wire result")
        let requests = LegacySSEURLProtocol.hub.requests()
        XCTAssertTrue(requests.contains { $0.httpMethod == "GET" && $0.url == endpoint })
        XCTAssertTrue(requests.contains { $0.httpMethod == "POST" && $0.url?.path == "/messages" && $0.url?.query == "session=wire" })
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "fixture.example" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic" })
    }

    func testDefaultURLSessionReceivesLegacyContentChanges() async throws {
        LegacySSEURLProtocol.hub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LegacySSEURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        let endpoint = URL(string: "https://fixture.example/sse")!
        let transport = try MCPLegacyCompatibleTransport(endpoint: endpoint, headerReferences: [:],
            resolver: { _ in "" }, authorizationResolver: nil, authorizationRefresher: nil, loader: loader)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let resources = await client.contentListFence(.resources)
        let prompts = await client.contentListFence(.prompts)
        LegacySSEURLProtocol.hub.send(Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/list_changed\"}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/prompts/list_changed\"}\n\n".utf8))
        for _ in 0..<200 {
            if (try? MCPReplyAuthority().adding(resources).commit {}) == nil,
               (try? MCPReplyAuthority().adding(prompts).commit {}) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await client.checkHealth()
    }

    func testDefaultURLSessionSubscribesToLegacyResourceAndReceivesUpdates() async throws {
        LegacySSEURLProtocol.hub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LegacySSEURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        let endpoint = URL(string: "https://fixture.example/sse")!
        let transport = try MCPLegacyCompatibleTransport(endpoint: endpoint, headerReferences: [:],
            resolver: { _ in "" }, authorizationResolver: nil, authorizationRefresher: nil, loader: loader)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let value = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(value)
        LegacySSEURLProtocol.hub.send(Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{\"uri\":\"fixture://one\"}}\n\n".utf8))
        for _ in 0..<200 {
            if (try? MCPReplyAuthority().adding(watch.fence).commit {}) == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(watch.fence).commit {})
        watch.cancel()
        for _ in 0..<200 {
            if LegacySSEURLProtocol.hub.messages().contains(where: { $0["method"] == .string("resources/unsubscribe") }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let methods = LegacySSEURLProtocol.hub.messages().compactMap { $0["method"]?.stringValue }
        XCTAssertTrue(methods.contains("resources/subscribe"))
        XCTAssertTrue(methods.contains("resources/unsubscribe"))
        try await client.checkHealth()
    }

    func testURLSessionSendsCancellationOnAcceptedUnansweredCall() async throws {
        LegacySSEURLProtocol.hub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LegacySSEURLProtocol.self]
        let loader = MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
        let endpoint = URL(string: "https://fixture.example/sse")!
        let transport = try MCPLegacyCompatibleTransport(endpoint: endpoint, headerReferences: ["Authorization": "keychain:synthetic"],
            resolver: { _ in "Bearer synthetic" }, authorizationResolver: nil, authorizationRefresher: nil, loader: loader)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let call = Task { try await client.callTool(name: "pending_tool", arguments: .object([:])) }
        defer { call.cancel() }
        for _ in 0..<200 {
            if LegacySSEURLProtocol.hub.messages().contains(where: { $0["method"] == .string("tools/call") }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        let messages = LegacySSEURLProtocol.hub.messages()
        let original = try XCTUnwrap(messages.first { $0["method"] == .string("tools/call") })
        let cancellations = messages.filter { $0["method"] == .string("notifications/cancelled") }
        XCTAssertEqual(cancellations.count, 1)
        XCTAssertEqual(cancellations.first?["params"]?.objectValue?["requestId"], original["id"])
        XCTAssertTrue(LegacySSEURLProtocol.hub.requests().allSatisfy {
            $0.url?.host == "fixture.example" && $0.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic"
        })
    }

    func testDefaultFactoryConnectsToIsolatedLegacyHTTPServer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-legacy-sse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appending(path: "port")
        let script = """
        import http.server,json,queue,sys,threading,urllib.parse
        events=queue.Queue()
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version='HTTP/1.1'
            def log_message(self,*args): pass
            def do_GET(self):
                if self.path!='/sse': self.send_response(404); self.send_header('Content-Length','0'); self.end_headers(); return
                self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.end_headers()
                self.wfile.write(b'event: endpoint\\ndata: /messages?session=isolated\\n\\n'); self.wfile.flush()
                try:
                    while True:
                        value=events.get()
                        self.wfile.write(b'event: message\\ndata: '+json.dumps(value).encode()+b'\\n\\n'); self.wfile.flush()
                except (BrokenPipeError,ConnectionResetError): pass
            def do_POST(self):
                body=self.rfile.read(int(self.headers.get('Content-Length','0')))
                if self.path=='/sse': self.send_response(405); self.send_header('Content-Length','0'); self.end_headers(); return
                if self.path!='/messages?session=isolated': self.send_response(404); self.send_header('Content-Length','0'); self.end_headers(); return
                req=json.loads(body); method=req.get('method')
                self.send_response(202); self.send_header('Content-Length','0'); self.end_headers()
                if 'id' not in req: return
                if method=='initialize': result={'protocolVersion':'2024-11-05'}
                elif method=='tools/list': result={'tools':[{'name':'loopback_tool','inputSchema':{'type':'object'}}]}
                elif method=='tools/call': result={'content':[{'type':'text','text':'loopback result'}]}
                elif method=='resources/list': result={'resources':[{'uri':'fixture://document','name':'Document'}]}
                elif method=='resources/read': result={'contents':[{'uri':'fixture://document','text':'loopback resource'}]}
                else: result={}
                events.put({'jsonrpc':'2.0','id':req['id'],'result':result})
        server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
        server.daemon_threads=True
        with open(sys.argv[1],'w') as output: output.write(str(server.server_address[1]))
        server.serve_forever()
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", script, ready.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        var port: Int?
        for _ in 0..<500 {
            if let value = try? String(contentsOf: ready, encoding: .utf8), let parsed = Int(value) { port = parsed; break }
            guard process.isRunning else { return XCTFail("Isolated server exited before starting") }
            try await Task.sleep(for: .milliseconds(10))
        }
        let boundPort = try XCTUnwrap(port)
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .legacySSE(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(boundPort)/sse")), headerReferences: [:]))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let service = MCPService(factory: factory)
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([config])
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.first?.name, "loopback_tool")
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let result = try await service.callTool(server: "fixture", name: "loopback_tool", arguments: .object([:]),
                                                expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(result.content.first?.text, "loopback result")
        let resources = try await service.listResources(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(resources.first?.uri, "fixture://document")
        let resource = try await service.readResource(server: "fixture", uri: "fixture://document", expectedConfigurationVersion: version,
                                                      authority: .init()) { _ in
            XCTFail("2024 server did not request a form")
            return .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(resource.contents.first?.text, "loopback resource")
    }
}
