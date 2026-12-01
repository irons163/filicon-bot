import Foundation
import XCTest
@testable import FiliconMCP

private actor HTTPNegotiationFixture: MCPHTTPGuardedDataLoading {
    enum Mode { case dual, legacy, version, mismatch, wrongID, unauthorized, methodNotFound400, methodNotFound404, methodNotFound200, legacyOffered, legacyWrongRequest, legacyContradiction, legacyMalformed, legacyDuplicate, legacyMissingRequest, legacyEmpty, legacyOversized }
    let mode: Mode
    let endpoint = URL(string: "https://fixture.example/mcp")!
    private(set) var methods: [String] = []
    init(_ mode: Mode) { self.mode = mode }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await load(request)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        return try await load(request)
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let data = try XCTUnwrap(request.httpBody)
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let method = try XCTUnwrap(rpc["method"] as? String)
        methods.append(method)
        let id = rpc["id"] as? Int ?? 0
        let status: Int
        let response: String
        var headers = ["Content-Type": "application/json"]
        if mode == .unauthorized { status = 401; response = "{}" }
        else if method == "server/discover" {
            XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2026-07-28")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Method"), "server/discover")
            switch mode {
            case .dual: status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"supportedVersions\":[\"2026-07-28\",\"2025-11-25\"]}}"
            case .legacy: status = 400; response = "{}"
            case .version, .wrongID: status = 400; response = "{\"jsonrpc\":\"2.0\",\"id\":\(mode == .wrongID ? id + 99 : id),\"error\":{\"code\":-32022,\"message\":\"unsupported\",\"data\":{\"supported\":[\"2099-01-01\"]}}}"
            case .methodNotFound400, .methodNotFound404, .methodNotFound200:
                status = mode == .methodNotFound400 ? 400 : mode == .methodNotFound404 ? 404 : 200
                response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32601,\"message\":\"unknown\"}}"
            case .legacyOffered, .legacyWrongRequest, .legacyContradiction, .legacyMalformed, .legacyDuplicate, .legacyMissingRequest, .legacyEmpty, .legacyOversized:
                status = 400
                let requested = mode == .legacyWrongRequest ? "2099-01-01" : "2026-07-28"
                let supported: String
                switch mode {
                case .legacyContradiction: supported = "[\"2025-11-25\",\"2026-07-28\"]"
                case .legacyMalformed: supported = "[\"2025-11-25\",42]"
                case .legacyDuplicate: supported = "[\"2025-11-25\",\"2025-11-25\"]"
                case .legacyEmpty: supported = "[]"
                case .legacyOversized: supported = "[\"2025-11-25\",\"\(String(repeating: "x", count: 129))\"]"
                default: supported = "[\"2025-11-25\"]"
                }
                let requestField = mode == .legacyMissingRequest ? "" : ",\"requested\":\"\(requested)\""
                response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32022,\"message\":\"unsupported\",\"data\":{\"supported\":\(supported)\(requestField)}}}"
            case .mismatch: status = 400; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32020,\"message\":\"header mismatch\"}}"
            case .unauthorized: fatalError()
            }
        } else if method == "initialize" {
            status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}"; headers["Mcp-Session-Id"] = "fixture-session"
        } else if method == "notifications/initialized" { status = 202; response = "" }
        else if method == "tools/list" { status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"send\",\"inputSchema\":{\"type\":\"object\"}}]}}" }
        else if method == "tools/call" {
            let params = try XCTUnwrap(rpc["params"] as? [String: Any])
            if mode != .dual {
                XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
                XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Session-Id"), "fixture-session")
                status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"legacy\"}]}}"
            } else if let answers = params["inputResponses"] as? [String: [String: String]], answers["confirm"]?["action"] == "decline", params["requestState"] as? String == "state" {
                status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"declined\"}]}}"
            } else {
                status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"input_required\",\"requestState\":\"state\",\"inputRequests\":{\"confirm\":{\"method\":\"elicitation/create\",\"params\":{\"message\":\"Confirm\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}}}}}"
            }
        }
        else if method == "resources/read" {
            let params = try XCTUnwrap(rpc["params"] as? [String: Any])
            XCTAssertEqual(params["uri"] as? String, "fixture://resource")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Name"), "fixture://resource")
            if let answers = params["inputResponses"] as? [String: [String: String]], answers["confirm"]?["action"] == "decline", params["requestState"] as? String == "resource-state" {
                status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"contents\":[{\"uri\":\"fixture://resource\",\"text\":\"resource data\"}]}}"
            } else {
                status = 200; response = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"input_required\",\"requestState\":\"resource-state\",\"inputRequests\":{\"confirm\":{\"method\":\"elicitation/create\",\"params\":{\"message\":\"Confirm\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{}}}}}}}"
            }
        }
        else { throw MCPError.unavailable("unexpected fixture request") }
        return .init(data: Data(response.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

extension HTTPNegotiationFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A streamable fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

final class MCPHTTPNegotiationTests: XCTestCase {
    func testMethodNotFoundAndExplicitLegacyVersionSelect2025() async throws {
        for mode in [HTTPNegotiationFixture.Mode.methodNotFound400, .methodNotFound404, .methodNotFound200, .legacyOffered] {
            for compatible in [false, true] {
                let fixture = HTTPNegotiationFixture(mode)
                let transport: any MCPTransport
                if compatible {
                    transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                        resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
                } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
                let client = MCPClient(serverIdentifier: "fixture", transport: transport)
                try await client.connect()
                let selected = await client.mode, methods = await fixture.methods
                XCTAssertEqual(selected, .legacy)
                XCTAssertEqual(methods, ["server/discover", "initialize", "notifications/initialized"])
                let result = try await client.callTool(name: "send", arguments: .object([:]))
                XCTAssertEqual(result.content.first?.text, "legacy")
                await client.close()
            }
        }
    }

    func testMalformedOrContradictoryVersionOfferCannotTriggerDowngrade() async throws {
        for mode in [HTTPNegotiationFixture.Mode.legacyWrongRequest, .legacyContradiction, .legacyMalformed, .legacyDuplicate, .legacyMissingRequest, .legacyEmpty, .legacyOversized] {
            for compatible in [false, true] {
                let fixture = HTTPNegotiationFixture(mode)
                let transport: any MCPTransport
                if compatible {
                    transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                        resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
                } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
                let client = MCPClient(serverIdentifier: "fixture", transport: transport)
                do { try await client.connect(); XCTFail("Malformed offers must not select another protocol") } catch {}
                let methods = await fixture.methods
                XCTAssertEqual(methods, ["server/discover"])
                await client.close()
            }
        }
    }
    func testLegacyCompatibleConfigurationPrefersModernHTTP() async throws {
        let fixture = HTTPNegotiationFixture(.dual)
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode, methods = await fixture.methods
        XCTAssertEqual(mode, .modern)
        XCTAssertEqual(methods, ["server/discover"])
        let result = try await client.callTool(name: "send", arguments: .object([:]), authority: .init()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "declined")
    }
    func testDualEraPrefersModern() async throws {
        let fixture = HTTPNegotiationFixture(.dual)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode, methods = await fixture.methods
        XCTAssertEqual(mode, .modern); XCTAssertEqual(methods, ["server/discover"])
    }
    func testLegacy400FallsBackToInitialize() async throws {
        let fixture = HTTPNegotiationFixture(.legacy)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode, methods = await fixture.methods
        XCTAssertEqual(mode, .legacy); XCTAssertEqual(methods, ["server/discover", "initialize", "notifications/initialized"])
    }
    func testRecognizedModernErrorsNeverFallback() async throws {
        for mode in [HTTPNegotiationFixture.Mode.version, .mismatch, .wrongID, .unauthorized] {
            for compatible in [false, true] {
                let fixture = HTTPNegotiationFixture(mode)
                let transport: any MCPTransport
                if compatible {
                    transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                        resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
                } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
                let client = MCPClient(serverIdentifier: "fixture", transport: transport)
                do { try await client.connect(); XCTFail("Must not fall back for modern or unauthorized errors") }
                catch let error as MCPError {
                    switch mode {
                    case .version: XCTAssertEqual(error, .unsupportedProtocol("2099-01-01"))
                    case .mismatch: XCTAssertEqual(error, .rpc(code: -32020, message: "header mismatch"))
                    case .wrongID: XCTAssertEqual(error, .mismatchedResponse)
                    case .unauthorized: XCTAssertEqual(error, .http(status: 401))
                    default: XCTFail("Unexpected fixture mode")
                    }
                }
                let methods = await fixture.methods
                XCTAssertEqual(methods, ["server/discover"])
                await client.close()
            }
        }
    }
    func testModernToolFormReturnsOnSameAuthorizedCall() async throws {
        let fixture = HTTPNegotiationFixture(.dual)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true)
        defer { Task { await client.close() } }
        let result = try await client.callTool(name: "send", arguments: .object([:]), authority: MCPReplyAuthority()) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Confirm"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "declined")
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["server/discover", "tools/list", "tools/call", "tools/call"])
    }
    func testModernResourceFormReturnsOnSameAuthorizedHTTPRead() async throws {
        let fixture = HTTPNegotiationFixture(.dual)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true)
        defer { Task { await client.close() } }
        let result = try await client.readResource(uri: "fixture://resource", authority: MCPReplyAuthority()) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Confirm"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.contents.first?.text, "resource data")
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["server/discover", "resources/read", "resources/read"])
    }
}
