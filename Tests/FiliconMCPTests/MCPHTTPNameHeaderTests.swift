import Foundation
import XCTest
@testable import FiliconMCP

private actor HTTPNameFixture: MCPHTTPDataLoading {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    private(set) var values: [String?] = []
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        values.append(request.value(forHTTPHeaderField: "Mcp-Name"))
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let id = try XCTUnwrap(object["id"] as? Int)
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}".utf8), response: response)
    }
}

final class MCPHTTPNameHeaderTests: XCTestCase {
    func testModernNameHeaderPreservesValuesAndResourceURI() async throws {
        let fixture = HTTPNameFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let values = ["name with space", " hello ", "名字", "=?base64?literal?=", String(repeating: "x", count: 600)]
        for (index, value) in values.enumerated() {
            _ = try await transport.request(.init(id: index + 1, method: "tools/call", params: .object(["name": .string(value)])))
        }
        let uri = "file:///tmp/文 件.txt"
        _ = try await transport.request(.init(id: 10, method: "resources/read", params: .object(["uri": .string(uri)])))
        let prompt = "review/程式"
        _ = try await transport.request(.init(id: 11, method: "prompts/get", params: .object(["name": .string(prompt)])))
        let actual = await fixture.values
        func encoded(_ value: String) -> String { "=?base64?\(Data(value.utf8).base64EncodedString())?=" }
        XCTAssertEqual(actual, [values[0], encoded(values[1]), encoded(values[2]), encoded(values[3]), values[4], encoded(uri), encoded(prompt)])
        await transport.close()
    }

    func testTaskRequestsRouteByTaskIdentifierInsteadOfName() async throws {
        let fixture = HTTPNameFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let methods = ["tasks/get", "tasks/update", "tasks/cancel", "tasks/get"]
        let identifiers = ["synthetic-task-1", "synthetic task 2", "=?base64?literal?=", "id\r\nInjected: value"]
        for (index, method) in methods.enumerated() {
            _ = try await transport.request(.init(id: index + 1, method: method, params: .object([
                "taskId": .string(identifiers[index]), "name": .string("must-not-route-by-name")
            ])))
        }
        let actual = await fixture.values
        XCTAssertEqual(actual, [identifiers[0], identifiers[1],
            "=?base64?\(Data(identifiers[2].utf8).base64EncodedString())?=",
            "=?base64?\(Data(identifiers[3].utf8).base64EncodedString())?="])
        await transport.close()
    }

    func testTaskRequestRejectsInvalidIdentifierBeforeSending() async throws {
        let fixture = HTTPNameFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let invalidValues: [MCPJSONValue?] = [nil, .string(""), .number(1), .string(String(repeating: "x", count: 8_193))]
        for (index, value) in invalidValues.enumerated() {
            var params: [String: MCPJSONValue] = [:]
            params["taskId"] = value
            do {
                _ = try await transport.request(.init(id: index + 1, method: "tasks/get", params: .object(params)))
                XCTFail("An invalid identifier must not be sent")
            } catch let error as MCPError {
                switch error {
                case .malformedMessage, .invalidConfiguration: break
                default: XCTFail("Unexpected error: \(error)")
                }
            }
        }
        let actual = await fixture.values
        XCTAssertTrue(actual.isEmpty)
        await transport.close()
    }
}
