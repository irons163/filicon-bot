import Foundation
import XCTest
@testable import FiliconMCP

private final class MCPStreamEventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    func value() -> Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class MCPStreamProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var starts = 0, chunks = 0, stops = 0
    func reset() { lock.lock(); starts = 0; chunks = 0; stops = 0; lock.unlock() }
    func start() { lock.lock(); starts += 1; lock.unlock() }
    func chunk() { lock.lock(); chunks += 1; lock.unlock() }
    func stop() { lock.lock(); stops += 1; lock.unlock() }
    func counts() -> (Int, Int, Int) { lock.lock(); defer { lock.unlock() }; return (starts, chunks, stops) }
}

private final class MCPStreamProtocol: URLProtocol, @unchecked Sendable {
    static let probe = MCPStreamProbe()
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.probe.start()
        if url.path == "/standalone-many" || url.path == "/standalone-oversize" {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if url.path == "/standalone-many" {
                let event = Data(("data: " + String(repeating: "x", count: 65_500) + "\n\n").utf8)
                for _ in 0..<70 { client?.urlProtocol(self, didLoad: event) }
            } else {
                client?.urlProtocol(self, didLoad: Data("data: ".utf8))
                let chunk = Data(repeating: 120, count: 65_536)
                for _ in 0..<65 { client?.urlProtocol(self, didLoad: chunk) }
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.path == "/session-expired" {
            if request.value(forHTTPHeaderField: "Mcp-Method") == "initialize" {
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "MCP-Session-Id": "expired"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            } else {
                let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil,
                                               headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            return
        }
        let headers = url.path == "/declared" ? ["Content-Type": "application/json", "Content-Length": "16777216"] : ["Content-Type": url.path.hasPrefix("/interaction") ? "text/event-stream" : "application/json"]
        let response = HTTPURLResponse(url: url, statusCode: url.path == "/expired" ? 404 : 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if url.path == "/stall" || url.path == "/expired" { return }
        if url.path.hasPrefix("/interaction") {
            let pieces: [String]
            if url.path == "/interaction-tools-changed" {
                pieces = ["data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n"]
            } else if url.path == "/interaction-cr" {
                pieces = ["data: {\"jsonrpc\":\"2.0\",\"id\":\"s1\",\"method\":\"elicitation/create\",\"params\":{}}\r\r"]
            } else {
                pieces = ["id: 1\r", "\ndata:\r\n\r\ndata: {\"jsonrpc\":\"2.0\",", "\"id\":\"s1\",\"method\":\"elicitation/create\",\"params\":{}}\n\n"]
            }
            for piece in pieces { client?.urlProtocol(self, didLoad: Data(piece.utf8)) }
            return
        }
        DispatchQueue.global().async { [self] in
            let bytes = Data(repeating: 0x20, count: 64 * 1_024)
            for _ in 0..<(url.path == "/exact" ? 64 : 256) {
                lock.lock(); let cancelled = stopped; lock.unlock()
                if cancelled { return }
                Self.probe.chunk(); client?.urlProtocol(self, didLoad: bytes)
                Thread.sleep(forTimeInterval: 0.003)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { lock.lock(); stopped = true; lock.unlock(); Self.probe.stop() }
}

private struct BufferedSSEFixture: MCPHTTPDataLoading {
    let body: String
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let response = HTTPURLResponse(url: try XCTUnwrap(request.url), statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/event-stream"])!
        return .init(data: Data(body.utf8), response: response)
    }
}

final class MCPHTTPStreamingSafetyTests: XCTestCase {
    private let endpoint = URL(string: "https://mcp.example.test/mcp")!
    private func loader() -> MCPSecureURLSessionLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPStreamProtocol.self]
        return MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false)
    }

    func testStandaloneStreamCanReceiveMoreThanFourMiBOfBoundedEvents() async throws {
        let url = URL(string: "https://mcp.example.test/standalone-many")!
        var request = URLRequest(url: url, timeoutInterval: 10); request.httpMethod = "GET"
        let count = MCPStreamEventCounter()
        let response = try await loader().loadStandaloneEvents(request, authority: .init(),
            onEvent: { data, _ in if data != nil { count.increment() } }, onRetry: { _ in }, onSessionExpired: {})
        XCTAssertEqual(count.value(), 70)
        XCTAssertTrue(response.data.isEmpty)
    }

    func testStandaloneStreamRejectsOversizedSingleEvent() async throws {
        let url = URL(string: "https://mcp.example.test/standalone-oversize")!
        var request = URLRequest(url: url, timeoutInterval: 10); request.httpMethod = "GET"
        do {
            _ = try await loader().loadStandaloneEvents(request, authority: .init(), onEvent: { _, _ in },
                                                       onRetry: { _ in }, onSessionExpired: {})
            XCTFail("Oversized incomplete event must fail")
        } catch { XCTAssertEqual(error as? MCPError, .outputLimitExceeded) }
    }

    func testStandaloneStreamDoesNotApplyAbsoluteResponseDeadline() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/interaction-stall")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MCPStreamProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 5); request.httpMethod = "GET"
        let transfer = MCPBoundedHTTPTransfer(endpoint: url, maximumBytes: 1_024, timeout: 0.1,
            allowRedirects: false, method: "GET", onStreamEvent: { _, _ in }, onStreamRetry: { _ in })
        let task = Task { try await transfer.perform(request, in: session) }
        defer { task.cancel() }
        try await waitForStart()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(MCPStreamProtocol.probe.counts().2, 0, "A live stream must not expire on an absolute response timer")
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must stop the stream") }
        catch is CancellationError {}
    }

    func testExpiredSessionHeadersRevokeBeforeStalledBodyFinishes() async throws {
        MCPStreamProtocol.probe.reset()
        let fence = MCPReplyFence(), url = URL(string: "https://mcp.example.test/expired")!
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("session", forHTTPHeaderField: "MCP-Session-Id")
        do {
            _ = try await loader().loadSessionAware(request, authority: nil, onEvent: nil, serverReply: false,
                                                   onSessionExpired: { fence.invalidate() })
            XCTFail("Session expiry must stop the stalled response")
        } catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        XCTAssertThrowsError(try MCPReplyAuthority().adding(fence).commit {})
        try await waitForStop()
    }

    func testDefaultTransportRetiresSessionWhen404BodyStalls() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/session-expired")!
        let transport = try MCPHTTPTransport(endpoint: url, loader: loader())
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do { _ = try await transport.request(.init(id: 2, method: "tools/list"), timeout: .seconds(3)); XCTFail("Expired session must fail") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        let starts = MCPStreamProtocol.probe.counts().0
        do { _ = try await transport.request(.init(id: 3, method: "tools/list"), timeout: .seconds(1)); XCTFail("Transport must be retired") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        XCTAssertEqual(MCPStreamProtocol.probe.counts().0, starts)
    }

    func testInvalidToolStartAuthorityNeverStartsURLSessionTask() async throws {
        MCPStreamProtocol.probe.reset()
        let fence = MCPReplyFence(); fence.invalidate()
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: loader())
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(1),
                                            authority: MCPReplyAuthority().adding(fence), serverRequestHandler: nil)
            XCTFail("Revoked authority must not start a request")
        } catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        XCTAssertEqual(MCPStreamProtocol.probe.counts().0, 0)
    }

    func testRevokedAuthorityDoesNotFollowRedirectAfterRequestStarted() throws {
        let original = URL(string: "https://mcp.example.test/original")!
        let destination = URL(string: "https://mcp.example.test/redirected")!
        let response = try XCTUnwrap(HTTPURLResponse(url: original, statusCode: 307, httpVersion: nil,
                                                    headerFields: ["Location": destination.absoluteString]))
        var request = URLRequest(url: original); request.httpMethod = "POST"
        var redirected = URLRequest(url: destination); redirected.httpMethod = "POST"
        let session = URLSession(configuration: .ephemeral), task = session.dataTask(with: request)
        defer { session.invalidateAndCancel() }
        let fence = MCPReplyFence()
        let transfer = MCPBoundedHTTPTransfer(endpoint: original, maximumBytes: 1_024, timeout: 3,
            allowRedirects: true, method: "POST", authority: MCPReplyAuthority().adding(fence))
        fence.invalidate()
        var followed: URLRequest?, completions = 0
        transfer.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) {
            followed = $0; completions += 1
        }
        XCTAssertEqual(completions, 1)
        XCTAssertNil(followed)
        let allowed = MCPBoundedHTTPTransfer(endpoint: original, maximumBytes: 1_024, timeout: 3,
            allowRedirects: true, method: "POST", authority: MCPReplyAuthority().adding(MCPReplyFence()))
        var allowedDestination: URL?
        allowed.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: redirected) {
            allowedDestination = $0?.url
        }
        XCTAssertEqual(allowedDestination, destination)
    }
    private func waitForStart() async throws {
        for _ in 0..<500 { if MCPStreamProtocol.probe.counts().0 > 0 { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Fixture request did not start")
    }
    private func waitForStop() async throws {
        for _ in 0..<500 { if MCPStreamProtocol.probe.counts().2 > 0 { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Fixture request did not stop")
    }

    func testDeclaredAndStreamedOversizeAreStoppedBeforeFullDownload() async throws {
        for path in ["declared", "stream"] {
            MCPStreamProtocol.probe.reset()
            let url = URL(string: "https://mcp.example.test/\(path)")!
            do { _ = try await loader().load(URLRequest(url: url)); XCTFail("Oversized response must fail") }
            catch let error as MCPError { XCTAssertEqual(error, .outputLimitExceeded) }
            try await waitForStop()
            let counts = MCPStreamProtocol.probe.counts()
            XCTAssertGreaterThan(counts.0, 0)
            XCTAssertLessThan(counts.1, path == "declared" ? 8 : 200)
        }
    }

    func testCancellationStopsAnAlreadyStartedStream() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/stall")!, loader = loader()
        let task = Task { try await loader.load(URLRequest(url: url)) }
        defer { task.cancel() }
        try await waitForStart(); task.cancel()
        do { _ = try await task.value; XCTFail("Cancellation must stop the stream") } catch is CancellationError {}
        try await waitForStop()
    }

    func testRevokedReplyAuthorityNeverStartsURLSessionRequest() async throws {
        MCPStreamProtocol.probe.reset()
        let fence = MCPReplyFence(); fence.invalidate()
        let authority = MCPReplyAuthority().adding(fence)
        let url = URL(string: "https://mcp.example.test/stall")!
        var request = URLRequest(url: url); request.httpMethod = "POST"; request.httpBody = Data("fixture".utf8)
        do { _ = try await loader().loadServerReply(request, authority: authority); XCTFail("Revoked reply must not start") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        XCTAssertEqual(MCPStreamProtocol.probe.counts().0, 0)
    }

    func testAbsoluteDeadlineStopsAStalledStream() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/stall")!
        let request = URLRequest(url: url, timeoutInterval: 1)
        do { _ = try await loader().load(request); XCTFail("Stalled stream must time out") }
        catch let error as MCPError { XCTAssertEqual(error, .timeout) }
        try await waitForStop()
    }

    func testResponseAtLimitIsAccepted() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/exact")!
        let response = try await loader().load(URLRequest(url: url))
        XCTAssertEqual(response.data.count, MCPHTTPTransport.maximumResponseBytes)
        XCTAssertEqual(MCPStreamProtocol.probe.counts().1, 64)
    }

    func testSSECannotHideServerRequestBeforeSuccessfulResponse() async throws {
        let body = #"data: {"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"Confirm"}}"# + "\n\n" +
                   #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: BufferedSSEFixture(body: body))
        do { _ = try await transport.request(.init(id: 1, method: "tools/call")); XCTFail("An unhandled server request must not be ignored") }
        catch let error as MCPError { if case .capabilityUnavailable = error {} else { XCTFail("Unexpected error: \(error)") } }
    }

    func testSSENotificationCanPrecedeTheResponse() async throws {
        let body = #"data: {"jsonrpc":"2.0","method":"notifications/progress","params":{}}"# + "\n\n" +
                   #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: BufferedSSEFixture(body: body))
        let response = try await transport.request(.init(id: 1, method: "tools/call"))
        XCTAssertEqual(response.id, 1)
    }

    func testToolListChangeCannotBeHiddenBySSESuccess() async throws {
        let body = #"data: {"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"# + "\n\n" +
                   #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: BufferedSSEFixture(body: body))
        do {
            _ = try await transport.request(.init(id: 1, method: "tools/call"))
            XCTFail("Changed tools must invalidate the connection")
        } catch {
            XCTAssertEqual(error as? MCPError, .toolCatalogChanged)
            XCTAssertTrue(error.localizedDescription.contains("remote outcome"))
        }
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"))
            XCTFail("A connection with a changed catalog must remain closed")
        } catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
    }

    func testOpenSSEStreamStopsOnToolListChange() async throws {
        MCPStreamProtocol.probe.reset()
        let url = URL(string: "https://mcp.example.test/interaction-tools-changed")!
        do {
            _ = try await loader().load(URLRequest(url: url, timeoutInterval: 3))
            XCTFail("A tool change must stop an open stream")
        } catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
        try await waitForStop()
    }

    func testSSEEmptyPrimingEventCanPrecedeTheResponse() async throws {
        let body = "id: cursor-1\r\ndata:\r\n\r\n" + #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[]}}"# + "\n\n"
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: BufferedSSEFixture(body: body))
        let response = try await transport.request(.init(id: 1, method: "tools/call"))
        XCTAssertEqual(response.id, 1)
    }

    func testSSEFramingAcrossEveryByteBoundary() throws {
        let input = Data("\u{feff}id: cursor\r\ndata:\r\n\r\n: keepalive\rdata: {\"message\":\rdata: \"你好\"}\r\r".utf8)
        var stream = MCPServerEventStream(), events: [Data] = []
        for byte in input { try stream.append(Data([byte])) { events.append($0) } }
        try stream.end { events.append($0) }
        XCTAssertEqual(events, [Data("{\"message\":\n\"你好\"}".utf8)])
    }

    func testSSEResumptionMetadataIncludesPrimingResetAndRetry() throws {
        let input = "\u{feff}id: cursor-1\r\ndata:\r\n\r\nretry: 1500\nid: cursor-2\ndata: hello\n\nid\ndata: world\n\n" +
                    "retry: invalid\nid: bad\u{0}id\ndata: last\n\nid: incomplete"
        var stream = MCPServerEventStream(), frames: [(String?, String?)] = [], retries: [UInt64] = []
        for byte in input.utf8 {
            try stream.appendWithMetadata(Data([byte]), onEvent: { data, id in
                frames.append((data.flatMap { String(data: $0, encoding: .utf8) }, id))
            }, onRetry: { retries.append($0) })
        }
        XCTAssertEqual(frames.count, 4)
        XCTAssertNil(frames[0].0); XCTAssertEqual(frames[0].1, "cursor-1")
        XCTAssertEqual(frames[1].0, "hello"); XCTAssertEqual(frames[1].1, "cursor-2")
        XCTAssertEqual(frames[2].0, "world"); XCTAssertEqual(frames[2].1, "")
        XCTAssertEqual(frames[3].0, "last"); XCTAssertEqual(frames[3].1, "")
        XCTAssertEqual(retries, [1500])
    }

    func testSSEDiscardsIncompleteEventAndRejectsInvalidUTF8() throws {
        var incomplete = MCPServerEventStream(), events: [Data] = []
        try incomplete.append(Data("data: incomplete\n".utf8)) { events.append($0) }
        try incomplete.end { events.append($0) }
        XCTAssertTrue(events.isEmpty)
        var invalid = MCPServerEventStream()
        XCTAssertThrowsError(try invalid.append(Data([0x64, 0x61, 0x74, 0x61, 0x3a, 0xff, 0x0a])) { _ in })
    }

    func testUnsupportedInteractionFailsBeforeServerClosesStream() async throws {
        for path in ["interaction", "interaction-cr"] {
            MCPStreamProtocol.probe.reset()
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MCPStreamProtocol.self]
            let transport = try MCPHTTPTransport(endpoint: URL(string: "https://mcp.example.test/\(path)")!,
                loader: MCPSecureURLSessionLoader(configuration: configuration, allowRedirects: false))
            do {
                _ = try await transport.request(.init(id: 1, method: "tools/call"), timeout: .seconds(2))
                XCTFail("An unsupported request must fail before the stream ends")
            } catch let error as MCPError {
                if case .capabilityUnavailable = error {} else { XCTFail("Unexpected error: \(error)") }
            }
            try await waitForStop()
        }
    }

    func testSSERejectsMalformedAndMultipleResponses() async throws {
        let response = #"data: {"jsonrpc":"2.0","id":1,"result":{}}"# + "\n\n"
        for prefix in ["data: invalid\n\n", #"data: {"jsonrpc":"2.0","id":2,"method":false}"# + "\n\n", response] {
            let transport = try MCPHTTPTransport(endpoint: endpoint, loader: BufferedSSEFixture(body: prefix + response))
            do { _ = try await transport.request(.init(id: 1, method: "tools/call")); XCTFail("Invalid event must fail") }
            catch let error as MCPError { if case .malformedMessage = error {} else { XCTFail("Unexpected error: \(error)") } }
        }
    }
}
