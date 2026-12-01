import Foundation
import XCTest
@testable import FiliconMCP

private actor StandardMCPHTTPFixture: MCPHTTPDataLoading {
    let endpoint = GmailMCPSetup.serverEndpoint
    let sessionValue: String
    private(set) var methods: [String] = []
    init(sessionValue: String = "session-fixture") { self.sessionValue = sessionValue }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        guard let body = request.httpBody,
              let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              let method = object["method"] as? String else { throw MCPError.malformedMessage("fixture") }
        methods.append(method)
        let id = object["id"] as? Int ?? 0
        if method != "initialize" && methods.count == 1 {
            return response(status: 400, body: "{}")
        }
        if method == "initialize" {
            guard request.value(forHTTPHeaderField: "MCP-Protocol-Version") == nil,
                  request.value(forHTTPHeaderField: "MCP-Session-Id") == nil else {
                throw MCPError.invalidConfiguration("Initialization sent a premature version or session")
            }
            return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"fixture\",\"version\":\"1\"}}}", session: sessionValue)
        }
        guard request.value(forHTTPHeaderField: "MCP-Protocol-Version") == "2025-11-25",
              request.value(forHTTPHeaderField: "MCP-Session-Id") == "session-fixture" else {
            throw MCPError.invalidConfiguration("Negotiated version or session missing")
        }
        if method == "notifications/initialized" { return response(status: 202, body: "") }
        if method == "tools/list" {
            return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"search_threads\",\"inputSchema\":{\"type\":\"object\"}}]}}")
        }
        throw MCPError.unavailable("Unexpected fixture method")
    }
    private func response(status: Int, body: String, session: String? = nil) -> MCPHTTPResponse {
        var headers = ["Content-Type": "application/json"]
        if let session { headers["MCP-Session-Id"] = session }
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

private actor UnauthorizedMCPHTTPFixture: MCPHTTPDataLoading {
    private(set) var methods: [String] = []
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        methods.append(try XCTUnwrap(object["method"] as? String))
        let response = HTTPURLResponse(url: GmailMCPSetup.serverEndpoint, statusCode: 401, httpVersion: nil, headerFields: nil)!
        return .init(data: Data(), response: response)
    }
}

final class MCPStandardHandshakeTests: XCTestCase {
    func testStandardStreamableHTTPFallsBackBeforeDiscoveringTools() async throws {
        let fixture = StandardMCPHTTPFixture()
        let transport = try MCPHTTPTransport(endpoint: GmailMCPSetup.serverEndpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "gmail", transport: transport)
        try await client.connect()
        let tools = try await client.listTools(), methods = await fixture.methods
        XCTAssertEqual(methods, ["server/discover", "initialize", "notifications/initialized", "tools/list"])
        XCTAssertEqual(tools.map(\.name), ["search_threads"])
    }

    func testMalformedSessionIsRejectedBeforeInitializedNotification() async throws {
        let fixture = StandardMCPHTTPFixture(sessionValue: "bad session")
        let transport = try MCPHTTPTransport(endpoint: GmailMCPSetup.serverEndpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "gmail", transport: transport)
        do { try await client.connect(); XCTFail("Invalid session header must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .malformedMessage("Invalid MCP session ID")) }
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["server/discover", "initialize"])
    }

    func testUnauthorizedInitializationDoesNotTryAlternateDiscovery() async throws {
        let fixture = UnauthorizedMCPHTTPFixture()
        let transport = try MCPHTTPTransport(endpoint: GmailMCPSetup.serverEndpoint, loader: fixture)
        let client = MCPClient(serverIdentifier: "gmail", transport: transport)
        do { try await client.connect(); XCTFail("Unauthorized initialization must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .http(status: 401)) }
        let methods = await fixture.methods
        XCTAssertEqual(methods, ["server/discover"])
    }
}
