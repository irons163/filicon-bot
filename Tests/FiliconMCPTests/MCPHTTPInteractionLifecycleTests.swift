import Foundation
import XCTest
@testable import FiliconMCP

private actor LifecycleGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private actor CompletedCallFixture: MCPHTTPEventDataLoading {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    let finalGate = LifecycleGate()
    let replyGate = LifecycleGate()
    private(set) var replies: [URLRequest] = []
    let holdReply: Bool
    let responseID: Int
    private let form = #"{"jsonrpc":"2.0","id":"form","method":"elicitation/create","params":{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}}"#
    private var result: String { "{\"jsonrpc\":\"2.0\",\"id\":\(responseID),\"result\":{\"content\":[]}}" }

    init(holdReply: Bool = false, responseID: Int = 1) {
        self.holdReply = holdReply
        self.responseID = responseID
    }

    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { throw MCPError.unavailable("Unexpected request") }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try onEvent(Data(form.utf8))
        await finalGate.wait()
        try onEvent(Data(result.utf8))
        let body = "data: \(form)\n\ndata: \(result)\n\n"
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200,
            httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        if holdReply { await replyGate.wait() }
        try authority.commit { replies.append(request) }
        return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: nil, headerFields: nil)!)
    }
}

final class MCPHTTPInteractionLifecycleTests: XCTestCase {
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<300 { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw MCPError.timeout
    }

    func testCompletedCallCancelsPendingFormWithoutWaitingForHandler() async throws {
        let fixture = CompletedCallFixture(), handlerGate = LifecycleGate()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        defer { Task { await handlerGate.release(); await fixture.finalGate.release(); await transport.close() } }
        let task = Task { try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(5)) { _ in
            await handlerGate.wait()
            return .result(.object(["action": .string("accept"), "content": .object(["private": .string("synthetic")])]))
        } }
        defer { task.cancel() }
        try await wait { await handlerGate.entered }
        await fixture.finalGate.release()
        let deadline = MCPInteractionDeadline<MCPRPCResponse>()
        let response = try await deadline.run(seconds: 1) { try await task.value }
        XCTAssertEqual(response.id, 1)
        await handlerGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let replies = await fixture.replies
        for reply in replies {
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply.httpBody)) as? [String: Any])
            XCTAssertEqual((body["result"] as? [String: Any])?["action"] as? String, "cancel")
        }
        XCTAssertEqual(replies.count, 1)
    }

    func testChosenReplyCanFinishAfterFinalResponse() async throws {
        let fixture = CompletedCallFixture(holdReply: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        defer { Task { await fixture.finalGate.release(); await fixture.replyGate.release(); await transport.close() } }
        let task = Task { try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(5)) { _ in
            .result(.object(["action": .string("accept")]))
        } }
        defer { task.cancel() }
        try await wait { await fixture.replyGate.entered }
        await fixture.finalGate.release()
        await fixture.replyGate.release()
        let response = try await task.value
        XCTAssertEqual(response.id, 1)
        let replies = await fixture.replies
        XCTAssertEqual(replies.count, 1)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(replies.first?.httpBody)) as? [String: Any])
        XCTAssertEqual((body["result"] as? [String: Any])?["action"] as? String, "accept")
    }

    func testMismatchedFinalResponseCancelsPendingHandler() async throws {
        let fixture = CompletedCallFixture(responseID: 2), handlerGate = LifecycleGate()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        defer { Task { await handlerGate.release(); await fixture.finalGate.release(); await transport.close() } }
        let task = Task { try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(5)) { _ in
            await handlerGate.wait()
            return .result(.object(["action": .string("accept")]))
        } }
        defer { task.cancel() }
        try await wait { await handlerGate.entered }
        await fixture.finalGate.release()
        do {
            _ = try await MCPInteractionDeadline<MCPRPCResponse>().run(seconds: 1) { try await task.value }
            XCTFail("Expected mismatched response")
        } catch let error as MCPError { XCTAssertEqual(error, .mismatchedResponse) }
        await handlerGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let replies = await fixture.replies
        XCTAssertTrue(replies.isEmpty)
    }
}
