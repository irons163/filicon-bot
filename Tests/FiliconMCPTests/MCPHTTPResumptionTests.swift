import Foundation
import XCTest
@testable import FiliconMCP

private final class ResumeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    func record(_ request: URLRequest) { lock.lock(); requests.append(request); lock.unlock() }
    func snapshot() -> [URLRequest] { lock.lock(); defer { lock.unlock() }; return requests }
    func reset() { lock.lock(); requests = []; lock.unlock() }
}

private final class ResumePendingStream: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: ResumeURLProtocol?
    func hold(_ stream: ResumeURLProtocol) { lock.lock(); pending = stream; lock.unlock() }
    func complete() {
        lock.lock(); let stream = pending; pending = nil; lock.unlock()
        guard let stream else { return }
        stream.client?.urlProtocol(stream, didLoad: Data((#"data: {"jsonrpc":"2.0","id":2,"result":{"content":[]}}"# + "\n\n").utf8))
        stream.client?.urlProtocolDidFinishLoading(stream)
    }
    func reset() { lock.lock(); pending = nil; lock.unlock() }
}

private actor ResumeRefreshProbe {
    private(set) var attempts = 0
    func refresh(_ rejected: String) -> String? {
        attempts += 1
        return rejected == "Bearer old" ? "Bearer new" : nil
    }
}

private actor ResumeRefreshGate {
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

private actor ResumeHandlerProbe {
    private(set) var calls = 0
    func handle() -> MCPServerReply { calls += 1; return .result(.object(["action": .string("cancel")])) }
}

private actor ResumeHandlerGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func handle() async -> MCPServerReply {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
        return .result(.object(["action": .string("accept")]))
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor CustomResumeLegacyLoader: MCPHTTPResumableDataLoading {
    let endpoint = URL(string: "https://example.test/custom")!
    private(set) var replyAuthorization: String?
    private var waiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    private let event = #"{"jsonrpc":"2.0","id":"server-2","method":"elicitation/create","params":{}}"#
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = object["id"] as? Int ?? 0
        return response(body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}", type: "application/json")
    }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse { try await load(request) }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse { try authority.commit {}; return try await load(request) }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
        onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse { try await load(request) }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit { replyAuthorization = request.value(forHTTPHeaderField: "Authorization") }
        let result = "data: \(event)\n\n" + #"data: {"jsonrpc":"2.0","id":2,"result":{"content":[]}}"# + "\n\n"
        waiter?.resume(returning: response(body: result, type: "text/event-stream")); waiter = nil
        return .init(data: Data(), response: HTTPURLResponse(url: endpoint, statusCode: 202, httpVersion: nil, headerFields: nil)!)
    }
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadResumable(request, authority: authority, onEvent: onEvent,
                                onAuthorizationRejected: { _ in nil }, onSessionExpired: onSessionExpired)
    }
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try authority.commit {}
        _ = try await onAuthorizationRejected("Bearer old")
        try onEvent(Data(event.utf8))
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
    private func response(body: String, type: String) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": type])!)
    }
}

private final class ResumeURLProtocol: URLProtocol, @unchecked Sendable {
    static let probe = ResumeProbe()
    static let pending = ResumePendingStream()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.probe.record(request)
        let method = request.value(forHTTPHeaderField: "Mcp-Method")
        let initialize = method == "initialize"
        let response: HTTPURLResponse
        let body: String
        if initialize {
            response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "MCP-Session-Id": "resume-session"])!
            body = #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-11-25"}}"#
        } else if method == "tools/call" {
            response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "text/event-stream"])!
            let event = ["/interactive", "/interactive-open", "/resume-auth-interactive"].contains(url.path) ? #"data: {"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"Confirm"}}"# + "\nid: second\n\n" : ""
            let cursor = url.path == "/no-cursor" ? "" : "id: first\n"
            if ["/response-then-drop", "/response-no-cursor-drop", "/wrong-response-drop", "/response-kept-open", "/interactive-open"].contains(url.path) {
                let eventID = url.path == "/response-no-cursor-drop" ? "" : "id: complete\n"
                let id = url.path == "/wrong-response-drop" ? 99 : 2
                body = "\(event)\(eventID)data: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[]}}\n\n"
            } else {
                body = "retry: \(url.path == "/long-retry" ? "5000" : "1")\n\(cursor)data:\n\n" + event
            }
        } else if request.httpMethod == "GET" {
            let rejected = ["/resume-auth", "/resume-auth-always", "/resume-auth-interactive", "/resume-auth-prompt", "/resume-auth-twice"].contains(url.path)
                && (url.path == "/resume-auth-always" || request.value(forHTTPHeaderField: "Authorization") != "Bearer new")
            response = HTTPURLResponse(url: url, statusCode: rejected ? 401 : 200, httpVersion: nil,
                headerFields: ["Content-Type": rejected ? "application/json" : "text/event-stream"])!
            let getCount = Self.probe.snapshot().filter { $0.httpMethod == "GET" }.count
            body = rejected ? "" : url.path == "/resume-auth-twice" && getCount == 2 ? "retry: 1\nid: second\ndata:\n\n" : url.path == "/resume-auth-prompt" ?
                #"data: {"jsonrpc":"2.0","id":"server-2","method":"elicitation/create","params":{"message":"Confirm"}}"# + "\n\n" :
                #"data: {"jsonrpc":"2.0","id":2,"result":{"content":[]}}"# + "\n\n"
        } else {
            let accepted = url.path != "/resume-auth-prompt" || request.value(forHTTPHeaderField: "Authorization") == "Bearer new"
            response = HTTPURLResponse(url: url, statusCode: accepted ? 202 : 401, httpVersion: nil, headerFields: [:])!
            body = ""
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        let secondResume = url.path == "/resume-auth-twice" && request.httpMethod == "GET" && response.statusCode == 200
            && Self.probe.snapshot().filter { $0.httpMethod == "GET" }.count == 2
        if (["/disconnect", "/response-then-drop", "/response-no-cursor-drop", "/wrong-response-drop"].contains(url.path) && method == "tools/call") || secondResume {
            // Allow URLSession to deliver the priming event before simulating
            // a later network interruption; an unread cursor cannot be used.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            }
        } else if url.path == "/resume-auth-prompt", request.httpMethod == "GET", response.statusCode == 200 {
            Self.pending.hold(self)
        } else if url.path == "/resume-auth-prompt", request.httpMethod == "POST", method == nil, response.statusCode == 202 {
            client?.urlProtocolDidFinishLoading(self)
            Self.pending.complete()
        } else if !["/response-kept-open", "/interactive-open"].contains(url.path) || method != "tools/call" {
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

final class MCPHTTPResumptionTests: XCTestCase {
    private func makeTransport(_ path: String) throws -> MCPHTTPTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        return try MCPHTTPTransport(endpoint: URL(string: "https://example.test\(path)")!,
                                    loader: MCPSecureURLSessionLoader(configuration: configuration))
    }
    func testToolResponseResumesWithGetWithoutResendingPost() async throws {
        ResumeURLProtocol.probe.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let endpoint = URL(string: "https://example.test/mcp")!
        let transport = try MCPHTTPTransport(endpoint: endpoint, loader: MCPSecureURLSessionLoader(configuration: configuration))
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        let resumed = try XCTUnwrap(requests.first { $0.httpMethod == "GET" })
        XCTAssertEqual(resumed.value(forHTTPHeaderField: "Last-Event-ID"), "first")
        XCTAssertEqual(resumed.value(forHTTPHeaderField: "MCP-Session-Id"), "resume-session")
        XCTAssertNil(resumed.httpBody)
    }

    func testInteractiveRequestIsHandledOnceAcrossResumption() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/interactive")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init()) { _ in
            .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertEqual(requests.first { $0.httpMethod == "GET" }?.value(forHTTPHeaderField: "Last-Event-ID"), "second")
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }.count, 1)
    }

    func testRetryDelayCannotOutliveOriginalRequestDeadline() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/long-retry")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(1), authority: .init(), serverRequestHandler: nil)
            XCTFail("Retry must respect the original deadline")
        } catch { XCTAssertEqual(error as? MCPError, .timeout) }
        XCTAssertFalse(ResumeURLProtocol.probe.snapshot().contains { $0.httpMethod == "GET" })
    }

    func testRevokedAuthorityPreventsResumptionGet() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/mcp"), fence = MCPReplyFence()
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: MCPReplyAuthority().adding(fence), serverRequestHandler: nil) }
        defer { call.cancel() }
        for _ in 0..<500 {
            if ResumeURLProtocol.probe.snapshot().contains(where: { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        fence.invalidate()
        do { _ = try await call.value; XCTFail("Revoked authority must stop resumption") } catch {}
        XCTAssertFalse(ResumeURLProtocol.probe.snapshot().contains { $0.httpMethod == "GET" })
    }

    func testNetworkDisconnectResumesUsingCursor() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/disconnect")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response: MCPRPCResponse
        do { response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init(), serverRequestHandler: nil) }
        catch {
            XCTFail("Network recovery failed: \(error); methods: \(ResumeURLProtocol.probe.snapshot().map { $0.httpMethod ?? "?" })")
            throw error
        }
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertEqual(requests.first { $0.httpMethod == "GET" }?.value(forHTTPHeaderField: "Last-Event-ID"), "first")
    }

    func testMissingCursorNeverResendsTool() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/no-cursor")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(2), authority: .init(), serverRequestHandler: nil)
            XCTFail("An incomplete stream without a cursor must fail")
        } catch {}
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertFalse(requests.contains { $0.httpMethod == "GET" })
    }

    func testCompleteResponseSurvivesSubsequentNetworkDisconnect() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/response-then-drop")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertFalse(requests.contains { $0.httpMethod == "GET" }, "A complete response needs no recovery request")
    }

    func testCompletedResponseWithoutCursorSurvivesDisconnect() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/response-no-cursor-drop")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        XCTAssertFalse(ResumeURLProtocol.probe.snapshot().contains { $0.httpMethod == "GET" })
    }

    func testWrongResponseIDIsStillRejectedAfterDisconnect() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/wrong-response-drop")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
                                            authority: .init(), serverRequestHandler: nil)
            XCTFail("A response for another request must not be accepted")
        } catch { XCTAssertEqual(error as? MCPError, .mismatchedResponse) }
        XCTAssertFalse(ResumeURLProtocol.probe.snapshot().contains { $0.httpMethod == "GET" })
    }

    func testCompleteResponseDoesNotWaitForServerToCloseStream() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/response-kept-open")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .milliseconds(400),
            authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        XCTAssertFalse(ResumeURLProtocol.probe.snapshot().contains { $0.httpMethod == "GET" })
    }

    func testInteractionBeforeCompleteOpenStreamIsStillAnswered() async throws {
        ResumeURLProtocol.probe.reset()
        let transport = try makeTransport("/interactive-open")
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init()) { _ in
            .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }.count, 1)
        XCTAssertFalse(requests.contains { $0.httpMethod == "GET" })
    }

    func testUnauthorizedResumeGetRefreshesWithoutRepeatingToolPost() async throws {
        ResumeURLProtocol.probe.reset()
        let refresh = ResumeRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
                                                   authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot()
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer old", "Bearer new"])
        let attempts = await refresh.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testRepeatedUnauthorizedResumeDoesNotRefreshAgainOrRepeatTool() async throws {
        ResumeURLProtocol.probe.reset()
        let refresh = ResumeRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth-always")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do {
            _ = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init(), serverRequestHandler: nil)
            XCTFail("Repeated 401 must fail")
        } catch { XCTAssertEqual(error as? MCPError, .http(status: 401)) }
        let requests = ResumeURLProtocol.probe.snapshot(), attempts = await refresh.attempts
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.count, 2)
        XCTAssertEqual(attempts, 1)
    }

    func testCloseDuringResumeRefreshCannotStartAnotherGet() async throws {
        ResumeURLProtocol.probe.reset()
        let gate = ResumeRefreshGate(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, _ in await gate.refresh() })
        defer { Task { await gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init(), serverRequestHandler: nil) }
        defer { call.cancel() }
        for _ in 0..<500 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        await transport.close()
        await gate.release()
        do { _ = try await call.value; XCTFail("Closed transport must not resume") } catch {}
        XCTAssertEqual(ResumeURLProtocol.probe.snapshot().filter { $0.httpMethod == "GET" }.count, 1)
    }

    func testInteractiveResumeRefreshDoesNotRepeatPromptOrTool() async throws {
        ResumeURLProtocol.probe.reset()
        let refresh = ResumeRefreshProbe(), handler = ResumeHandlerProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth-interactive")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init()) { _ in
            await handler.handle()
        }
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot(), prompts = await handler.calls, attempts = await refresh.attempts
        XCTAssertEqual(prompts, 1); XCTAssertEqual(attempts, 1)
        XCTAssertEqual(requests.filter { $0.value(forHTTPHeaderField: "Mcp-Method") == "tools/call" }.count, 1)
        XCTAssertEqual(requests.filter { $0.httpMethod == "GET" }.count, 2)
    }

    func testRevocationDuringResumeRefreshCannotStartAnotherGet() async throws {
        ResumeURLProtocol.probe.reset()
        let gate = ResumeRefreshGate(), fence = MCPReplyFence(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, _ in await gate.refresh() })
        defer { Task { await gate.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: MCPReplyAuthority().adding(fence), serverRequestHandler: nil) }
        defer { call.cancel() }
        for _ in 0..<500 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        fence.invalidate(); await gate.release()
        do { _ = try await call.value; XCTFail("Revoked authority must stop the GET") } catch {}
        XCTAssertEqual(ResumeURLProtocol.probe.snapshot().filter { $0.httpMethod == "GET" }.count, 1)
    }

    func testPromptAfterResumeRefreshUsesUpdatedCredentialForReply() async throws {
        ResumeURLProtocol.probe.reset(); ResumeURLProtocol.pending.reset()
        let refresh = ResumeRefreshProbe(), handler = ResumeHandlerProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth-prompt")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { ResumeURLProtocol.pending.reset(); Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init()) { _ in
            await handler.handle()
        }
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot(), count = await handler.calls
        let replies = requests.filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.value(forHTTPHeaderField: "Authorization"), "Bearer new")
    }

    func testRevokedOriginalAuthorityBlocksReplyAfterResumeRefresh() async throws {
        ResumeURLProtocol.probe.reset(); ResumeURLProtocol.pending.reset()
        let refresh = ResumeRefreshProbe(), handler = ResumeHandlerGate(), fence = MCPReplyFence()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth-prompt")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { ResumeURLProtocol.pending.reset(); Task { await handler.release(); await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3),
            authority: MCPReplyAuthority().adding(fence)) { _ in await handler.handle() } }
        defer { call.cancel() }
        for _ in 0..<500 { if await handler.entered { break }; try await Task.sleep(for: .milliseconds(5)) }
        let entered = await handler.entered
        XCTAssertTrue(entered)
        fence.invalidate(); await handler.release()
        do { _ = try await call.value; XCTFail("Revoked authority must block the server reply") } catch {}
        let replies = ResumeURLProtocol.probe.snapshot().filter { $0.httpMethod == "POST" && $0.value(forHTTPHeaderField: "Mcp-Method") == nil }
        XCTAssertTrue(replies.isEmpty)
    }

    func testCustomResumableLoaderPropagatesRefreshedReplyCredential() async throws {
        let fixture = CustomResumeLegacyLoader(), refresh = ResumeRefreshProbe()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["Authorization": "keychain:fixture"],
            secretResolver: { _ in "Bearer old" }, loader: fixture,
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(3), authority: .init()) { _ in
            .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(response.id, 2)
        let authorization = await fixture.replyAuthorization
        XCTAssertEqual(authorization, "Bearer new")
    }

    func testRefreshedCredentialPersistsAcrossAnotherResume() async throws {
        ResumeURLProtocol.probe.reset()
        let refresh = ResumeRefreshProbe(), configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ResumeURLProtocol.self]
        let transport = try MCPHTTPTransport(endpoint: URL(string: "https://example.test/resume-auth-twice")!,
            headerReferences: ["Authorization": "keychain:fixture"], secretResolver: { _ in "Bearer old" },
            loader: MCPSecureURLSessionLoader(configuration: configuration),
            authorizationRefresher: { _, _, rejected in await refresh.refresh(rejected) })
        defer { Task { await transport.close() } }
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let response = try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5), authority: .init(), serverRequestHandler: nil)
        XCTAssertEqual(response.id, 2)
        let requests = ResumeURLProtocol.probe.snapshot().filter { $0.httpMethod == "GET" }
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer old", "Bearer new", "Bearer new"])
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Last-Event-ID"), "second")
        let attempts = await refresh.attempts
        XCTAssertEqual(attempts, 1)
    }
}
