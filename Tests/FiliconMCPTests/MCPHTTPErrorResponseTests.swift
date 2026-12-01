import Foundation
import XCTest
@testable import FiliconMCP

private struct HTTPErrorFixture: MCPHTTPDataLoading {
    let status: Int
    let contentType: String
    let body: Data
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": contentType])!
        return MCPHTTPResponse(data: body, response: response)
    }
}

final class MCPHTTPErrorResponseTests: XCTestCase {
    private let endpoint = URL(string: "https://example.invalid/mcp")!

    private func body(id: Int = 7, code: Int = -32021, jsonrpc: String = "2.0", includeResult: Bool = false) throws -> Data {
        var object: [String: Any] = ["jsonrpc": jsonrpc, "id": id, "error": ["code": code, "message": "Missing client capability"]]
        if includeResult { object["result"] = ["unexpected": true] }
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testModernBadRequestPreservesKnownProtocolErrors() async throws {
        for code in [-32020, -32021, -32022, -32600, -32601, -32602, -32700] {
            let loader = try HTTPErrorFixture(status: 400, contentType: "application/json", body: body(code: code))
            let transport = try MCPHTTPTransport(endpoint: endpoint, loader: loader)
            let response = try await transport.request(.init(id: 7, method: "tools/call"))
            XCTAssertEqual(response.id, 7)
            XCTAssertEqual(response.error?.code, code)
            await transport.close()
        }
    }

    func testModernBadRequestRejectsMismatchedOrConflictingResponses() async throws {
        for payload in [try body(id: 8), try body(jsonrpc: "1.0"), try body(includeResult: true)] {
            let transport = try MCPHTTPTransport(endpoint: endpoint, loader: HTTPErrorFixture(status: 400, contentType: "application/json", body: payload))
            do {
                _ = try await transport.request(.init(id: 7, method: "tools/call"))
                XCTFail("An invalid error response must not be accepted")
            } catch let error as MCPError { XCTAssertEqual(error, .mismatchedResponse) }
            await transport.close()
        }
    }

    func testHTTPAuthenticationLegacyAndUnknownErrorsKeepTheirExistingMeaning() async throws {
        let scenarios: [(Int, String, Bool, Int)] = [
            (401, "application/json", false, -32021),
            (404, "application/json", false, -32021),
            (400, "text/plain", false, -32021),
            (400, "application/json", true, -32021),
            (400, "application/json", false, -31999)
        ]
        for (status, contentType, legacy, code) in scenarios {
            let loader = try HTTPErrorFixture(status: status, contentType: contentType, body: body(code: code))
            let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: legacy, loader: loader)
            do {
                _ = try await transport.request(.init(id: 7, method: "tools/call"))
                XCTFail("The HTTP error must not be treated as a successful response")
            } catch let error as MCPError { XCTAssertEqual(error, .http(status: status)) }
            await transport.close()
        }
    }
}
