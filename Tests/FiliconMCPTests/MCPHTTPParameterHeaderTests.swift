import Foundation
import XCTest
@testable import FiliconMCP

private actor ParameterHeaderGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ParameterHeaderFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let interactive: Bool
    let gate: ParameterHeaderGate?
    private(set) var calls: [URLRequest] = []
    init(interactive: Bool = false, gate: ParameterHeaderGate? = nil) { self.interactive = interactive; self.gate = gate }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse { try await load(request) }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority, onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        if object["method"] as? String == "tools/call", let gate { await gate.wait() }
        try authority.commit {}
        return try await load(request)
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let body = try XCTUnwrap(request.httpBody)
        let rpc = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let method = try XCTUnwrap(rpc["method"] as? String), id = try XCTUnwrap(rpc["id"] as? Int)
        let result: String
        switch method {
        case "server/discover": result = #"{"resultType":"complete","supportedVersions":["2026-07-28"]}"#
        case "tools/list": result = #"{"resultType":"complete","tools":[{"name":"valid","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"},"nested":{"type":"object","properties":{"active":{"type":"boolean","x-mcp-header":"Active"},"count":{"type":"integer","x-mcp-header":"Count"}}}}}},{"name":"duplicate","inputSchema":{"type":"object","properties":{"a":{"type":"string","x-mcp-header":"Region"},"b":{"type":"boolean","x-mcp-header":"region"}}}},{"name":"conditional","inputSchema":{"type":"object","anyOf":[{"properties":{"x":{"type":"string","x-mcp-header":"Secret"}}}]}},{"name":"number","inputSchema":{"type":"object","properties":{"x":{"type":"number","x-mcp-header":"Amount"}}}}]}"#
        case "tools/call":
            calls.append(request)
            if interactive && calls.count == 1 {
                result = #"{"resultType":"input_required","requestState":"opaque","inputRequests":{"confirm":{"method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}}}"#
            } else { result = #"{"resultType":"complete","content":[{"type":"text","text":"ok"}]}"# }
        default: throw MCPError.unavailable("unexpected fixture request")
        }
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}".utf8), response: response)
    }
}

extension ParameterHeaderFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        XCTFail("A modern fixture must not open a legacy SSE stream")
        throw MCPError.unavailable("Unexpected old SSE fallback")
    }
}

private struct ParameterHeaderFactory: MCPConnectionFactory {
    let fixture: ParameterHeaderFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
    }
}

final class MCPHTTPParameterHeaderTests: XCTestCase {
    func testCompatibleModernHTTPValidatesAndSendsParameterHeaders() async throws {
        let fixture = ParameterHeaderFixture()
        let transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
            resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true)
        defer { Task { await client.close() } }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["valid"])
        let result = try await client.callTool(name: "valid", arguments: .object(["region": .string("west")]), authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(result.content.first?.text, "ok")
        let calls = await fixture.calls
        XCTAssertEqual(calls.first?.value(forHTTPHeaderField: "Mcp-Param-Region"), "west")
    }
    func testCatalogExcludesInvalidMappingsAndSendsApprovedNestedValues() async throws {
        let fixture = ParameterHeaderFixture()
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture))
        defer { Task { await client.close() } }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["valid"])
        let args: MCPJSONValue = .object(["region": .string(" 台北 "), "nested": .object(["active": .bool(true), "count": .number(42)])])
        let result = try await client.callTool(name: "valid", arguments: args, authority: MCPReplyAuthority(), serverRequestHandler: nil)
        XCTAssertEqual(result.content.first?.text, "ok")
        let requests = await fixture.calls
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Param-Region"), "=?base64?\(Data(" 台北 ".utf8).base64EncodedString())?=")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Param-Active"), "true")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Param-Count"), "42")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let params = try XCTUnwrap(object["params"] as? [String: Any])
        XCTAssertNil(params["headers"])
    }
    func testConfiguredParameterHeadersCannotOverrideToolArguments() throws {
        for key in ["MCP-PARAM-region", "mcp-method", "Mcp-Name", "MCP-Protocol-Version", "mcp-session-id"] {
            XCTAssertThrowsError(try MCPHTTPTransport(endpoint: URL(string: "https://fixture.example/mcp")!, headerReferences: [key:"fixture"]))
        }
    }

    func testInteractiveRetryRetainsTheSameParameterHeaders() async throws {
        let fixture = ParameterHeaderFixture(interactive: true)
        let client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture), supportsElicitationForm: true)
        defer { Task { await client.close() } }
        _ = try await client.listTools()
        let result = try await client.callTool(name: "valid", arguments: .object(["region": .string("east")]), authority: MCPReplyAuthority()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "ok")
        let requests = await fixture.calls
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Mcp-Param-Region") }, ["east", "east"])
    }

    func testAuthorizedServiceUsesCatalogSchemaForParameterHeaders() async throws {
        let fixture = ParameterHeaderFixture()
        let service = MCPService(factory: ParameterHeaderFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: fixture.endpoint, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.map(\.name), ["valid"])
        let tool = try XCTUnwrap(catalog.tools.first), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let coordinator = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: coordinator)
        let args: MCPJSONValue = .object(["region": .string("west")])
        let target = await coordinator.makeTarget(serverIdentifier: "fixture", accountIdentifier: "test-account",
            conversationIdentifier: "test-conversation", toolName: "valid", arguments: args, configurationVersion: version)
        guard case .approvalRequired(let approval) = await coordinator.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await coordinator.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let result = try await dispatcher.dispatch(target: target, arguments: args, receipt: XCTUnwrap(resolved), expectedConfigurationVersion: version) { _ in
            XCTFail("Unexpected form")
            return .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(result.content.first?.text, "ok")
        let calls = await fixture.calls
        XCTAssertEqual(calls.first?.value(forHTTPHeaderField: "Mcp-Param-Region"), "west")
    }

    func testRediscoveryRevokesPendingToolBeforeHeaderHandoff() async throws {
        for compatible in [false, true] {
            let gate = ParameterHeaderGate(), fixture = ParameterHeaderFixture(gate: gate)
            let transport: any MCPTransport
            if compatible {
                transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                    resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
            } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            defer { Task { await gate.release(); await client.close() } }
            _ = try await client.listTools()
            let task = Task { try await client.callTool(name: "valid", arguments: .object(["region": .string("west")])) }
            for _ in 0..<500 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
            let entered = await gate.entered
            XCTAssertTrue(entered)
            _ = try await client.listTools()
            await gate.release()
            do { _ = try await task.value; XCTFail("A stale schema must not reach the send boundary") } catch {}
            let calls = await fixture.calls
            XCTAssertTrue(calls.isEmpty)
        }
    }

    func testHeaderExtractionRejectsInvalidValuesAndOmitsNulls() throws {
        let schema: MCPJSONValue = .object(["type": .string("object"), "properties": .object([
            "count": .object(["type": .string("integer"), "x-mcp-header": .string("Count")]),
            "active": .object(["type": .string("boolean"), "x-mcp-header": .string("Active")])
        ])])
        let mapping = try MCPHTTPParameterHeaders(schema: schema)
        XCTAssertEqual(try mapping.extract(from: .object(["count": .null])), [:])
        for number in [1.5, 9_007_199_254_740_992, -9_007_199_254_740_992] as [Double] {
            XCTAssertThrowsError(try mapping.extract(from: .object(["count": .number(number)])))
        }
        XCTAssertThrowsError(try mapping.extract(from: .object(["active": .string("true")])))
        XCTAssertEqual(try mapping.extract(from: .object(["count": .number(-9_007_199_254_740_991)])), ["Mcp-Param-Count": "-9007199254740991"])
    }

    func testAnnotationInArraySchemaIsRejectedButLiteralExampleIsNotSchema() throws {
        let bad: MCPJSONValue = .object(["properties": .object(["items": .object(["type": .string("array"), "items": .object(["type": .string("string"), "x-mcp-header": .string("Bad")])])])])
        XCTAssertThrowsError(try MCPHTTPParameterHeaders(schema: bad))
        let valid: MCPJSONValue = .object(["properties": .object(["value": .object(["type": .string("string"), "x-mcp-header": .string("Value"), "default": .object(["x-mcp-header": .string("not-an-annotation")])])])])
        XCTAssertNoThrow(try MCPHTTPParameterHeaders(schema: valid))
    }
}
