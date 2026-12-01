import Foundation
import XCTest
@testable import FiliconMCP

private actor HTTPHandoffCapture {
    private var authority: MCPReplyAuthority?
    func record(_ value: MCPReplyAuthority?) { authority = value }
    func attempt() throws { try XCTUnwrap(authority).commit {} }
}

private actor HTTPServerCancellationFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    private var event: (@Sendable (Data) throws -> Void)?
    private var pending: CheckedContinuation<MCPHTTPResponse, any Error>?
    init(endpoint: URL) { self.endpoint = endpoint }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        event = onEvent
        try onEvent(Data(#"{"jsonrpc":"2.0","id":"web","method":"elicitation/create","params":{}}"#.utf8))
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { throw MCPError.unavailable("Unexpected request") }
    func cancelServerRequest() throws {
        let callback = try XCTUnwrap(event)
        try callback(Data(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"web"}}"#.utf8))
        try callback(Data(#"{"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#.utf8))
        let body = "data: {\"jsonrpc\":\"2.0\",\"id\":\"web\",\"method\":\"elicitation/create\",\"params\":{}}\n\n" +
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":\"web\"}}\n\n" +
            "data: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}\n\n"
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!
        pending?.resume(returning: .init(data: Data(body.utf8), response: response)); pending = nil
    }
}

private actor MCPContentChangeInteractiveFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    let changes: MCPContentChangeFeed
    private(set) var replacement: MCPReplyFence?
    init(endpoint: URL, changes: MCPContentChangeFeed) { self.endpoint = endpoint; self.changes = changes }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let changed = #"{"jsonrpc":"2.0","method":"notifications/resources/list_changed"}"#
        try onEvent(Data(changed.utf8))
        replacement = changes.fence(for: .resources)
        let body = "data: \(changed)\n\n" + #"data: {"jsonrpc":"2.0","id":1,"result":{}}"# + "\n\n"
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200,
            httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!)
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await load(request, onEvent: { _ in }) }
}

private struct MCPChangedToolsInteractiveFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let changed = #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#
        try onEvent(Data(changed.utf8))
        let body = "data: \(changed)\n\n" + #"data: {"jsonrpc":"2.0","id":1,"result":{}}"# + "\n\n"
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200,
            httpVersion: nil, headerFields: ["Content-Type": "text/event-stream"])!)
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: { _ in })
    }
}

private actor MCPConcurrentToolChangeFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    let afterChange: MCPInteractionGate?
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var cancelled = false
    private(set) var replies = 0
    init(endpoint: URL, afterChange: MCPInteractionGate? = nil) { self.endpoint = endpoint; self.afterChange = afterChange }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        if object["id"] as? Int == 2 {
            do { try onEvent(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)) }
            catch {
                if let afterChange { await afterChange.wait() }
                throw error
            }
            return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"])!)
        }
        try onEvent(Data(#"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{}}"#.utf8))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled { continuation.resume(throwing: CancellationError()) }
                else { waiter = continuation }
            }
        } onCancel: { Task { await self.cancel() } }
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        throw MCPError.unavailable("Unexpected noninteractive request")
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit {
            replies += 1
            return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: nil, headerFields: nil)!)
        }
    }
    private func cancel() { cancelled = true; waiter?.resume(throwing: CancellationError()); waiter = nil }
}

private actor MCPInteractionFixture: MCPHTTPEventDataLoading {
    private let endpoint: URL
    private let duplicate: Bool
    private let replyStatus: Int
    private let beforeReplyCommit: MCPInteractionGate?
    private let sessionID: String?
    private var firstUnauthorized: Bool
    private(set) var requestAuthorization: [String?] = []
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var cancelled = false
    private(set) var replies: [URLRequest] = []
    private let event = #"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"Continue?","requestedSchema":{"type":"object","properties":{}}}}"#

    init(endpoint: URL, duplicate: Bool = false, replyStatus: Int = 202, firstUnauthorized: Bool = false,
         beforeReplyCommit: MCPInteractionGate? = nil, sessionID: String? = nil) {
        self.endpoint = endpoint; self.duplicate = duplicate; self.replyStatus = replyStatus
        self.firstUnauthorized = firstUnauthorized; self.beforeReplyCommit = beforeReplyCommit
        self.sessionID = sessionID
    }

    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        requestAuthorization.append(request.value(forHTTPHeaderField: "Authorization"))
        if let body = request.httpBody,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           object["method"] as? String == "initialize" { return try handle(request) }
        if firstUnauthorized {
            firstUnauthorized = false
            return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        try onEvent(Data(event.utf8))
        if duplicate { try onEvent(Data(event.utf8)) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelled { continuation.resume(throwing: CancellationError()) }
                else { waiter = continuation }
            }
        } onCancel: { Task { await self.cancel() } }
    }

    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try handle(request) }
    private func handle(_ request: URLRequest) throws -> MCPHTTPResponse {
        if let body = request.httpBody,
           let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
           object["method"] as? String == "initialize" {
            let id = object["id"] as? Int ?? 0
            var headers = ["Content-Type": "application/json"]
            if let sessionID { headers["MCP-Session-Id"] = sessionID }
            let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: headers)!
            return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}".utf8), response: response)
        }
        replies.append(request)
        let response = HTTPURLResponse(url: endpoint, statusCode: replyStatus, httpVersion: nil, headerFields: nil)!
        let initial = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                                      headerFields: ["Content-Type": "text/event-stream"])!
        let body = "data: \(event)\n\n" + #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        if replyStatus == 202 { waiter?.resume(returning: .init(data: Data(body.utf8), response: initial)); waiter = nil }
        return .init(data: Data(), response: response)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        if let beforeReplyCommit { await beforeReplyCommit.wait() }
        return try authority.commit { try handle(request) }
    }

    private func cancel() { cancelled = true; waiter?.resume(throwing: CancellationError()); waiter = nil }
}

private actor MCPInteractionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor MCPInteractionBarrier {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
            if waiting.count == 2 {
                let ready = waiting; waiting.removeAll()
                for item in ready { item.resume() }
            }
        }
    }
}

private actor ParallelInteractionFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    private var waiters: [Int: CheckedContinuation<MCPHTTPResponse, any Error>] = [:]
    private(set) var answers: [String: String] = [:]
    init(endpoint: URL) { self.endpoint = endpoint }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = try XCTUnwrap(object["id"] as? Int)
        try onEvent(Data(event(id).utf8))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiters[id] = $0 }
        } onCancel: { Task { await self.cancel(id) } }
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try handle(request) }
    private func handle(_ request: URLRequest) throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let serverID = try XCTUnwrap(object["id"] as? String)
        let id = try XCTUnwrap(Int(serverID.replacingOccurrences(of: "server-", with: "")))
        let result = try XCTUnwrap(object["result"] as? [String: String])
        answers[serverID] = result["action"]
        let stream = "data: \(event(id))\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}\n\n"
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        waiters.removeValue(forKey: id)?.resume(returning: .init(data: Data(stream.utf8), response: response))
        return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: nil, headerFields: nil)!)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit { try handle(request) }
    }
    private func event(_ id: Int) -> String { "{\"jsonrpc\":\"2.0\",\"id\":\"server-\(id)\",\"method\":\"elicitation/create\"}" }
    private func cancel(_ id: Int) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}

private struct OmittedServerEventFixture: MCPHTTPEventDataLoading {
    let endpoint: URL
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { throw MCPError.unavailable("Unexpected reply") }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        let body = #"data: {"jsonrpc":"2.0","id":"hidden","method":"elicitation/create"}"# + "\n\n" +
                   #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        return .init(data: Data(body.utf8), response: response)
    }
}

private final class MCPInteractionURLProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var original: MCPInteractionURLProtocol?
    private var savedReplies: [URLRequest] = []
    private var replyBodies: [Data?] = []
    private var allRequests: [URLRequest] = []
    func reset() { lock.lock(); original = nil; savedReplies = []; replyBodies = []; allRequests = []; lock.unlock() }
    func seen(_ request: URLRequest) { lock.lock(); allRequests.append(request); lock.unlock() }
    func attach(_ value: MCPInteractionURLProtocol) { lock.lock(); original = value; lock.unlock() }
    func takeOriginal(_ request: URLRequest, body: Data?) -> MCPInteractionURLProtocol? {
        lock.lock(); savedReplies.append(request); replyBodies.append(body); let value = original; original = nil; lock.unlock(); return value
    }
    func replies() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return savedReplies }
    func requests() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return allRequests }
    func firstReplyBody() -> Data? { lock.lock(); defer { lock.unlock() }; return replyBodies.first ?? nil }
}

private final class MCPInteractionURLProtocol: URLProtocol, @unchecked Sendable {
    static let probe = MCPInteractionURLProbe()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.probe.seen(request)
        guard let url = request.url else { return }
        if request.value(forHTTPHeaderField: "Mcp-Method") == "initialize" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "MCP-Session-Id": "session-synthetic"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } else if request.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" {
            Self.probe.attach(self)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"data: {"jsonrpc":"2.0","id":42,"method":"elicitation/create","params":{"message":"Confirm"}}"#.utf8) + Data("\n\n".utf8))
        } else {
            let original = Self.probe.takeOriginal(request, body: Self.body(of: request))
            let response = HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            if let original {
                original.client?.urlProtocol(original, didLoad: Data(#"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"#.utf8) + Data("\n\n".utf8))
                original.client?.urlProtocolDidFinishLoading(original)
            }
        }
    }
    override func stopLoading() {}
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }
}

final class MCPHTTPInteractionTests: XCTestCase {
    func testServerCancellationAndTerminalResponseRevokeOnlyPendingHandoffs() throws {
        let lifecycle = MCPHTTPInteractionLifecycle()
        let first = MCPServerRequest(jsonrpc: "2.0", id: .integer(1), method: "elicitation/create", params: nil)
        let second = MCPServerRequest(jsonrpc: "2.0", id: .integer(2), method: "elicitation/create", params: nil)
        let one = try XCTUnwrap(try lifecycle.register(first, isPing: false).0)
        let two = try XCTUnwrap(try lifecycle.register(second, isPing: false).0)
        let oneAuthority = MCPReplyAuthority().adding(one.handoffFence)
        let twoAuthority = MCPReplyAuthority().adding(two.handoffFence)
        try oneAuthority.commit {}; try twoAuthority.commit {}
        XCTAssertTrue(lifecycle.cancel(.integer(1)) === one)
        XCTAssertThrowsError(try oneAuthority.commit {})
        try twoAuthority.commit {}
        XCTAssertEqual(try lifecycle.finish().count, 1)
        XCTAssertThrowsError(try twoAuthority.commit {})
    }

    func testCancelledHTTPCallRevokesHandoffBeforeUncooperativeHandlerReturns() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint), gate = MCPInteractionGate(), capture = HTTPHandoffCapture()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { request in
                try XCTUnwrap(request.handoffAuthority).commit {}
                await capture.record(request.handoffAuthority)
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            }
        }
        defer { task.cancel(); Task { await gate.release(); await transport.close() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled call must fail") } catch {}
        do { try await capture.attempt(); XCTFail("Cancelled interaction must reject handoff") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.release()
    }

    func testHTTPServerCancellationRevokesHandoffAndKeepsOriginalCall() async throws {
        let fixture = HTTPServerCancellationFixture(endpoint: endpoint), gate = MCPInteractionGate(), capture = HTTPHandoffCapture()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { request in
                try XCTUnwrap(request.handoffAuthority).commit {}
                await capture.record(request.handoffAuthority)
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            }
        }
        defer { task.cancel(); Task { await gate.release(); await transport.close() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        try await fixture.cancelServerRequest()
        do { try await capture.attempt(); XCTFail("Server-cancelled interaction must reject handoff") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        _ = try await task.value
        await gate.release()
    }

    func testLegacyResourceUpdateTargetsExactLiveWatches() throws {
        let feed = MCPContentChangeFeed()
        let first = try feed.watchResource(uri: "fixture://one")
        let second = try feed.watchResource(uri: "fixture://one")
        let other = try feed.watchResource(uri: "fixture://two")
        first.cancel()
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"fixture://one"}}"#.utf8)
        XCTAssertTrue(try MCPHTTPTransport.isSSENotification(notification, changes: feed))
        XCTAssertThrowsError(try MCPReplyAuthority().adding(first.fence).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(second.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        XCTAssertThrowsError(try MCPHTTPTransport.isSSENotification(Data(#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{}}"#.utf8), changes: feed))
    }
    func testStreamedContentChangeIsNotReplayedWhenParsingFinalBody() async throws {
        let endpoint = URL(string: "https://example.test/mcp")!, changes = MCPContentChangeFeed()
        let fixture = MCPContentChangeInteractiveFixture(endpoint: endpoint, changes: changes)
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: fixture)
        await transport.setContentChangeFeed(changes)
        defer { Task { await transport.close() } }
        let original = changes.fence(for: .resources)
        _ = try await transport.request(.init(id: 1, method: "resources/list"))
        let captured = await fixture.replacement
        let replacement = try XCTUnwrap(captured)
        XCTAssertThrowsError(try MCPReplyAuthority().adding(original).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(replacement).commit {})
    }
    func testToolChangeFencesReplyBeforeLoaderReportsError() async throws {
        try await verifyToolChangeFencesReply(interactive: true)
        try await verifyToolChangeFencesReply(interactive: false)
    }

    private func verifyToolChangeFencesReply(interactive: Bool) async throws {
        let endpoint = URL(string: "https://example.test/mcp")!
        let handlerGate = MCPInteractionGate(), changeGate = MCPInteractionGate()
        let fixture = MCPConcurrentToolChangeFixture(endpoint: endpoint, afterChange: changeGate)
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let first = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(5)) { _ in
                await handlerGate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { first.cancel(); Task { await handlerGate.release(); await changeGate.release() } }
        for _ in 0..<200 where !(await handlerGate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let handlerEntered = await handlerGate.entered
        XCTAssertTrue(handlerEntered)
        let second = Task {
            if interactive {
                return try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5)) { _ in
                    .result(.object([:]))
                }
            }
            return try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5))
        }
        defer { second.cancel() }
        for _ in 0..<200 where !(await changeGate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let changeEntered = await changeGate.entered
        XCTAssertTrue(changeEntered)
        await handlerGate.release()
        try await Task.sleep(for: .milliseconds(150))
        let repliesBeforeError = await fixture.replies
        XCTAssertEqual(repliesBeforeError, 0)
        await changeGate.release()
        do { _ = try await second.value; XCTFail("Tool change must fail") }
        catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
        do { _ = try await first.value; XCTFail("Reply must not be sent") } catch {}
    }

    func testToolChangeCancelsAnotherPendingInteractionBeforeReply() async throws {
        let endpoint = URL(string: "https://example.test/mcp")!
        let fixture = MCPConcurrentToolChangeFixture(endpoint: endpoint), gate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let finished = expectation(description: "pending interaction is cancelled")
        let first = Task {
            defer { finished.fulfill() }
            return try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(5)) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { first.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
                .result(.object([:]))
            }
            XCTFail("Tool change must fail")
        } catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
        await fulfillment(of: [finished], timeout: 1)
        do { _ = try await first.value; XCTFail("Pending interaction must be cancelled") } catch {}
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let replies = await fixture.replies
        XCTAssertEqual(replies, 0)
    }

    func testInteractiveStreamRejectsToolListChange() async throws {
        let endpoint = URL(string: "https://example.test/mcp")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: MCPChangedToolsInteractiveFixture(endpoint: endpoint))
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), serverRequestHandler: { _ in
                XCTFail("A notification is not a server request")
                return .result(.object([:]))
            })
            XCTFail("Tool changes must invalidate the interactive stream")
        } catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"))
            XCTFail("A changed connection must remain closed")
        } catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
    }

    private let endpoint = URL(string: "https://mcp.example.test/mcp")!

    func testServerRequestIsAnsweredBeforeOriginalResponseFinishes() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "fixture"],
            legacy: true, secretResolver: { _ in "Bearer synthetic" }, loader: fixture)
        let response = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { request in
            XCTAssertEqual(request.id, .string("server-1"))
            XCTAssertEqual(request.method, "elicitation/create")
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(response.id, 1)
        let replies = await fixture.replies
        XCTAssertEqual(replies.count, 1)
        let request = try XCTUnwrap(replies.first)
        XCTAssertEqual(request.url, endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
        XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), MCPProtocol.legacy)
        XCTAssertNil(request.value(forHTTPHeaderField: "Mcp-Method"))
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["id"] as? String, "server-1")
        XCTAssertEqual((object["result"] as? [String: String])?["action"], "decline")
    }

    func testReadRetryPreservesInteractionAndUsesRefreshedAuthorization() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint, firstUnauthorized: true)
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "fixture"], legacy: true,
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, _ in "Bearer new" })
        let response = try await transport.request(.init(id: 1, method: "tools/list"), timeout: .seconds(3)) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(response.id, 1)
        let authorizations = await fixture.requestAuthorization
        XCTAssertEqual(authorizations, ["Bearer old", "Bearer new"])
        let replies = await fixture.replies
        XCTAssertEqual(replies.first?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
    }

    func testURLSessionPerformsARealInFlightServerRequestRoundTrip() async throws {
        MCPInteractionURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPInteractionURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: endpoint, headerReferences: ["Authorization": "fixture"],
            legacy: true, secretResolver: { _ in "Bearer synthetic" },
            loader: MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false))
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response: MCPRPCResponse
        do {
            response = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3),
                                                   authority: MCPReplyAuthority()) { request in
                XCTAssertEqual(request.id, .integer(42))
                return .result(.object(["action": .string("decline")]))
            }
        } catch {
            let seen = MCPInteractionURLProtocol.probe.requests().map { "method=\($0.value(forHTTPHeaderField: "Mcp-Method") ?? "reply"),body=\($0.httpBody?.count ?? -1)" }
            XCTFail("Round trip failed: \(error); requests: \(seen)")
            return
        }
        XCTAssertEqual(response.id, 1)
        let request = try XCTUnwrap(MCPInteractionURLProtocol.probe.replies().first)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic")
        XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Session-Id"), "session-synthetic")
        XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), MCPProtocol.legacy)
        let body = try XCTUnwrap(MCPInteractionURLProtocol.probe.firstReplyBody())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["id"] as? Int, 42)
        XCTAssertEqual((json["result"] as? [String: String])?["action"], "decline")
    }

    func testConcurrentCallsKeepTheirHandlersAndRepliesSeparate() async throws {
        let fixture = ParallelInteractionFixture(endpoint: endpoint), barrier = MCPInteractionBarrier()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        async let first = transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { request in
            XCTAssertEqual(request.id, .string("server-1"))
            await barrier.wait()
            return .result(.object(["action": .string("decline")]))
        }
        async let second = transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { request in
            XCTAssertEqual(request.id, .string("server-2"))
            await barrier.wait()
            return .result(.object(["action": .string("accept")]))
        }
        let results = try await [first, second]
        XCTAssertEqual(results.map(\.id), [1, 2])
        let answers = await fixture.answers
        XCTAssertEqual(answers, ["server-1": "decline", "server-2": "accept"])
    }

    func testCloseCancelsAllConcurrentHandlersWithoutWaitingForThem() async throws {
        let fixture = ParallelInteractionFixture(endpoint: endpoint)
        let firstGate = MCPInteractionGate(), secondGate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let first = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                await firstGate.wait(); return .result(.object(["action": .string("accept")]))
            }
        }
        let second = Task {
            try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3)) { _ in
                await secondGate.wait(); return .result(.object(["action": .string("accept")]))
            }
        }
        defer { first.cancel(); second.cancel(); Task { await firstGate.release(); await secondGate.release() } }
        for _ in 0..<200 {
            let a = await firstGate.entered, b = await secondGate.entered
            if a && b { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstEntered = await firstGate.entered, secondEntered = await secondGate.entered
        XCTAssertTrue(firstEntered && secondEntered)
        await transport.close()
        for task in [first, second] {
            do { _ = try await task.value; XCTFail("Closed transport must cancel all calls") }
            catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        }
        await firstGate.release(); await secondGate.release()
        try await Task.sleep(for: .milliseconds(100))
        let answers = await fixture.answers
        XCTAssertTrue(answers.isEmpty)
    }

    func testTimedOutHandlerCannotSendLateResponse() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint), gate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(1)) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        do { _ = try await task.value; XCTFail("Timeout must end the exchange") }
        catch let error as MCPError { XCTAssertEqual(error, .timeout) }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let count = await fixture.replies.count
        XCTAssertEqual(count, 0)
    }

    func testRevocationAfterHandlerAndBeforeHTTPCommitPreventsReply() async throws {
        let gate = MCPInteractionGate(), fixture = MCPInteractionFixture(endpoint: endpoint, beforeReplyCommit: gate)
        let fence = MCPReplyFence()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                MCPServerReply.result(.object(["action": .string("accept")])).guarded(by: fence)
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        fence.invalidate()
        await gate.release()
        do { _ = try await task.value; XCTFail("Revoked reply must not be sent") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let count = await fixture.replies.count
        XCTAssertEqual(count, 0)
    }

    func testClosedTransportRejectsLateHandlerResponse() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint), gate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        await transport.close()
        do { _ = try await task.value; XCTFail("Closed transport must end without waiting for the handler") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let count = await fixture.replies.count
        XCTAssertEqual(count, 0)
    }

    func testCancelledCallerCannotSendLateHandlerResponse() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint), gate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled caller must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let count = await fixture.replies.count
        XCTAssertEqual(count, 0)
    }

    func testReinitializationInvalidatesPendingInteractionEvenWithoutSessionID() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint), gate = MCPInteractionGate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        let task = Task {
            try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<200 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        _ = try await transport.request(.init(id: 2, method: "initialize"))
        do { _ = try await task.value; XCTFail("Reinitialization must end the interaction without waiting for the handler") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let count = await fixture.replies.count
        XCTAssertEqual(count, 0)
    }

    func testServerReplyMustBeAcceptedWith202() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint, replyStatus: 403)
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                .error(.init(code: -32601, message: "Unsupported"))
            }
            XCTFail("Rejected reply must fail the original request")
        } catch let error as MCPError {
            if case .unavailable = error {} else { XCTFail("Unexpected error: \(error)") }
        }
        let replies = await fixture.replies
        let reply = try XCTUnwrap(replies.first)
        let body = try XCTUnwrap(reply.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["result"])
        XCTAssertEqual((json["error"] as? [String: Any])?["code"] as? Int, -32601)
    }

    func testExpiredSessionOnServerReplySurfacesAsConnectionFailure() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint, replyStatus: 404, sessionID: "expired")
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        _ = try await transport.request(.init(id: 5, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                .result(.object(["action": .string("cancel")]))
            }
            XCTFail("Expired session must fail the interaction")
        } catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        do { _ = try await transport.request(.init(id: 6, method: "tools/list")); XCTFail("Expired transport must be retired") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
    }

    func testDuplicateServerRequestIDFails() async throws {
        let fixture = MCPInteractionFixture(endpoint: endpoint, duplicate: true)
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: fixture)
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                .result(.object(["action": .string("decline")]))
            }
            XCTFail("A repeated server request ID must fail")
        } catch let error as MCPError {
            if case .malformedMessage = error {} else { XCTFail("Unexpected error: \(error)") }
        }
        let count = await fixture.replies.count
        XCTAssertLessThanOrEqual(count, 1)
    }

    func testLoaderCannotHideAnUnhandledServerRequest() async throws {
        let transport = try MCPHTTPTransport(endpoint: endpoint, legacy: true, loader: OmittedServerEventFixture(endpoint: endpoint))
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(3)) { _ in
                XCTFail("No event was delivered")
                return .result(.object(["action": .string("accept")]))
            }
            XCTFail("A server request omitted by the event loader must fail")
        } catch let error as MCPError {
            if case .capabilityUnavailable = error {} else { XCTFail("Unexpected error: \(error)") }
        }
    }
}
