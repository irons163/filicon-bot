import Foundation
import XCTest
@testable import FiliconMCP

private actor URLHandoffCapture {
    private var authority: MCPReplyAuthority?
    func record(_ value: MCPReplyAuthority?) { authority = value }
    func attempt() throws { try XCTUnwrap(authority).commit {} }
}

private actor URLInteractionGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async {
        entered = true
        if !opened { await withCheckedContinuation { continuation = $0 } }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private actor URLInteractionTransport: MCPInteractiveTransport, MCPGuardedTransport, MCPTransportRetirementObserving {
    let modern: Bool
    let params: MCPJSONValue
    private(set) var requests: [MCPRPCRequest] = []
    private(set) var legacyReply: MCPServerReply?
    private let fence = MCPReplyFence()

    init(modern: Bool, params: MCPJSONValue) { self.modern = modern; self.params = params }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await perform(request, handler: nil)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await perform(request, handler: serverRequestHandler)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit {}
        return try await perform(request, handler: serverRequestHandler)
    }
    private func perform(_ request: MCPRPCRequest, handler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        requests.append(request)
        switch request.method {
        case "initialize":
            if modern { return .init(id: request.id, error: .init(code: -32601, message: "modern")) }
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)]))
        case "server/discover":
            return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)])]))
        case "tools/call":
            if modern, request.params?.objectValue?["inputResponses"] == nil {
                return .init(id: request.id, result: .object(["resultType": .string("input_required"),
                    "requestState": .string("opaque"), "inputRequests": .object(["confirm": .object([
                        "method": .string("elicitation/create"), "params": params])])]))
            }
            if !modern, let handler {
                legacyReply = try await handler(.init(jsonrpc: "2.0", id: .integer(2), method: "elicitation/create", params: params))
            }
            return .init(id: request.id, result: .object(["resultType": .string("complete"), "content": .array([])]))
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func retirementFence() async -> MCPReplyFence? { fence }
    func close() async { fence.invalidate() }
}

private actor URLRequiredTransport: MCPInteractiveTransport, MCPGuardedTransport, MCPTransportRetirementObserving {
    let items: [MCPJSONValue]
    let repeatedError: Bool
    private let fence = MCPReplyFence()
    private(set) var calls: [MCPRPCRequest] = []
    init(items: [MCPJSONValue], repeatedError: Bool = false) { self.items = items; self.repeatedError = repeatedError }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse { try perform(request) }
    func request(_ request: MCPRPCRequest, timeout: Duration, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse { try perform(request) }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit { try perform(request) }
    }
    private func perform(_ request: MCPRPCRequest) throws -> MCPRPCResponse {
        switch request.method {
        case "initialize": return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)]))
        case "tools/call", "resources/read", "prompts/get":
            calls.append(request)
            if calls.count == 1 || repeatedError {
                return .init(id: request.id, error: .init(code: -32042, message: "External interaction required",
                    data: .object(["elicitations": .array(items)])))
            }
            if request.method == "resources/read" {
                return .init(id: request.id, result: .object(["contents": .array([.object(["uri": .string("fixture://one"), "text": .string("done")])])]))
            }
            if request.method == "prompts/get" {
                return .init(id: request.id, result: .object(["messages": .array([.object(["role": .string("user"), "content": .object(["type": .string("text"), "text": .string("done")])])])]))
            }
            return .init(id: request.id, result: .object(["content": .array([.object(["type": .string("text"), "text": .string("done")])])]))
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func retirementFence() async -> MCPReplyFence? { fence }
    func close() async { fence.invalidate() }
}

final class MCPElicitationURLTests: XCTestCase {
    func testCompletionNotificationsAreScopedAndCannotBeReused() async throws {
        let feed = MCPContentChangeFeed(), other = MCPContentChangeFeed()
        try feed.observeNotification(method: "notifications/elicitation/complete", params: ["elicitationId": "unknown"])
        let first = try XCTUnwrap(feed.watchURLCompletion(id: "first"))
        let second = try XCTUnwrap(feed.watchURLCompletion(id: "second"))
        let isolated = try XCTUnwrap(other.watchURLCompletion(id: "first"))
        let notification = Data(#"{"jsonrpc":"2.0","method":"notifications/elicitation/complete","params":{"elicitationId":"first"}}"#.utf8)
        XCTAssertTrue(try MCPHTTPTransport.isSSENotification(notification, changes: feed))
        XCTAssertTrue(try MCPHTTPTransport.isSSENotification(notification, changes: feed))
        let completed = await first.waitForCompletion()
        XCTAssertTrue(completed)
        XCTAssertNil(feed.watchURLCompletion(id: "first"))
        second.cancel(); isolated.cancel()
        let unrelated = await second.waitForCompletion()
        let otherConnection = await isolated.waitForCompletion()
        XCTAssertFalse(unrelated)
        XCTAssertFalse(otherConnection)
        let previouslyUnknown = try XCTUnwrap(feed.watchURLCompletion(id: "unknown"))
        previouslyUnknown.cancel()
        let unknownWasIgnored = await previouslyUnknown.waitForCompletion()
        XCTAssertFalse(unknownWasIgnored)
    }
    func testCompletionTrackingIsBoundedWithoutRejectingTheInteraction() {
        let feed = MCPContentChangeFeed()
        for index in 0..<1_024 {
            let watch = feed.watchURLCompletion(id: "id-\(index)")
            XCTAssertNotNil(watch)
            watch?.cancel()
        }
        XCTAssertNil(feed.watchURLCompletion(id: "after-limit"))
    }
    func testReusedIdentifierRetiresAnAmbiguousActiveWatch() async throws {
        let feed = MCPContentChangeFeed()
        let watch = try XCTUnwrap(feed.watchURLCompletion(id: "reused"))
        XCTAssertNil(feed.watchURLCompletion(id: "reused"))
        feed.urlInteractionCompleted(id: "reused")
        let reported = await watch.waitForCompletion()
        XCTAssertFalse(reported)
    }
    private func params(_ url: String = "https://login.example.test/authorize?state=a%2Fb", id: MCPJSONValue? = .string("one")) -> MCPJSONValue {
        var values: [String: MCPJSONValue] = ["mode": .string("url"), "message": .string("Connect account"), "url": .string(url)]
        if let id { values["elicitationId"] = id }
        return .object(values)
    }

    func testValidatesExactURLAndLegacyIdentifier() throws {
        let input = try MCPElicitationURL(params: params(), requiresElicitationID: true)
        XCTAssertEqual(input.originalURL, "https://login.example.test/authorize?state=a%2Fb")
        XCTAssertEqual(input.host, "login.example.test")
        XCTAssertEqual(input.elicitationID, "one")
        XCTAssertEqual(try MCPElicitationURL(params: params("https://xn--fsqu00a.xn--55qx5d/a"), requiresElicitationID: true).host, "xn--fsqu00a.xn--55qx5d")
        XCTAssertNoThrow(try MCPElicitationURL(params: params("http://127.0.0.1:39871/callback", id: nil), requiresElicitationID: false))
        XCTAssertThrowsError(try MCPElicitationURL(params: params(id: nil), requiresElicitationID: true))
        XCTAssertThrowsError(try MCPElicitationURL(params: params(id: .number(1)), requiresElicitationID: false))
        for value in ["javascript:alert(1)", "file:///tmp/x", "http://login.example.test/x", "https://user:pass@example.test/x",
                      "https://example.test\\@evil.test/x", "https://example.test/a b", "https://example.test/a\n",
                      "https://x%2ey.example/a", "https://example.test:99999/a"] {
            XCTAssertThrowsError(try MCPElicitationURL(params: params(value), requiresElicitationID: true), value)
        }
    }

    func testURLRequiredRetriesOnlyAfterEveryExplicitAcceptance() async throws {
        for outcome in ["accept", "decline", "cancel", "revoked", "repeat"] {
            let first = params("https://login.example.test/one", id: .string("one"))
            let second = params("https://login.example.test/two", id: .string("two"))
            let fixture = URLRequiredTransport(items: [first, second], repeatedError: outcome == "repeat")
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
            let guardFence = MCPReplyFence()
            do {
                let result = try await client.callTool(name: "send", arguments: .object(["recipient": .string("original")]), authority: .init()) { request in
                    XCTAssertTrue(request.retriesOriginalRequest)
                    try XCTUnwrap(request.handoffAuthority).commit {}
                    if outcome == "revoked" {
                        guardFence.invalidate()
                        return MCPServerReply.result(.object(["action": .string("accept")])).guarded(by: guardFence)
                    }
                    return .result(.object(["action": .string(outcome == "decline" ? "decline" : outcome == "cancel" ? "cancel" : "accept")]))
                }
                XCTAssertEqual(outcome, "accept"); XCTAssertEqual(result.content.first?.text, "done")
            } catch let error as MCPError {
                switch outcome {
                case "decline", "cancel", "revoked": XCTAssertEqual(error, .cancelled)
                case "repeat": if case .rpc(code: -32042, _) = error {} else { XCTFail("Unexpected \(error)") }
                default: XCTFail("Unexpected \(error)")
                }
            }
            let calls = await fixture.calls
            XCTAssertEqual(calls.count, outcome == "accept" || outcome == "repeat" ? 2 : 1)
            if calls.count == 2 {
                XCTAssertNotEqual(calls[0].id, calls[1].id)
                XCTAssertEqual(calls[0].params, calls[1].params)
            }
            await client.close()
        }
    }

    func testMalformedURLRequiredBatchNeverPresentsAnyURL() async throws {
        let good = params("https://login.example.test/one", id: .string("one"))
        for batch in [[MCPJSONValue](), [good, good], [good, params("https://user@example.test/a", id: .string("two"))],
                      Array(repeating: good, count: 17)] {
            let fixture = URLRequiredTransport(items: batch)
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
            do {
                _ = try await client.callTool(name: "send", arguments: .object([:]), authority: .init()) { _ in
                    XCTFail("Invalid batch must fail before presentation")
                    return .result(.object(["action": .string("accept")]))
                }
                XCTFail("Invalid batch must fail")
            } catch let error as MCPError {
                if case .malformedMessage = error {} else { XCTFail("Unexpected \(error)") }
            }
            let calls = await fixture.calls
            XCTAssertEqual(calls.count, 1)
            await client.close()
        }
    }

    func testRequiredURLRetriesResourceAndPromptWithOriginalParameters() async throws {
        for method in ["resources/read", "prompts/get"] {
            let fixture = URLRequiredTransport(items: [params()])
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
            let handler: MCPServerRequestHandler = { request in
                XCTAssertTrue(request.retriesOriginalRequest)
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
            let calls = await fixture.calls
            XCTAssertEqual(calls.count, 2)
            if calls.count == 2 {
                XCTAssertEqual(calls[0].method, method)
                XCTAssertNotEqual(calls[0].id, calls[1].id)
                XCTAssertEqual(calls[0].params, calls[1].params)
            }
            await client.close()
        }
    }

    func testCancellingRequiredURLRevokesHandoffAndPreventsRetryEvenIfHandlerIgnoresCancellation() async throws {
        let fixture = URLRequiredTransport(items: [params()])
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
        let gate = URLInteractionGate(), capture = URLHandoffCapture()
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: .init()) { request in
                await capture.record(request.handoffAuthority)
                await gate.wait()
                return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.open(); await client.close() } }
        for _ in 0..<500 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled call must not retry") } catch {}
        do { try await capture.attempt(); XCTFail("Cancelled URL handoff must be revoked") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.open()
        let calls = await fixture.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testModernURLIsOptInAndRetriesWithNoContent() async throws {
        for enabled in [false, true] {
            let fixture = URLInteractionTransport(modern: true, params: params(id: nil))
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true,
                                   supportsElicitationURL: enabled)
            let handled = MCPReplyFence()
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { request in
                    XCTAssertTrue(enabled)
                    XCTAssertEqual(try MCPElicitationURL(params: request.params, requiresElicitationID: false).host, "login.example.test")
                    handled.invalidate()
                    return .result(.object(["action": .string("accept")]))
                }
                XCTAssertTrue(enabled)
            } catch {
                guard !enabled, case MCPError.capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") }
            }
            let requests = await fixture.requests
            let discover = try XCTUnwrap(requests.first { $0.method == "server/discover" })
            let capability = discover.params?.objectValue?["_meta"]?.objectValue?["io.modelcontextprotocol/clientCapabilities"]?.objectValue?["elicitation"]?.objectValue
            XCTAssertEqual(capability?["url"] != nil, enabled)
            let calls = requests.filter { $0.method == "tools/call" }
            XCTAssertEqual(calls.count, enabled ? 2 : 1)
            if enabled {
                XCTAssertEqual(calls.last?.params?.objectValue?["requestState"], .string("opaque"))
                XCTAssertEqual(calls.last?.params?.objectValue?["inputResponses"], .object(["confirm": .object(["action": .string("accept")])]))
            }
            await client.close()
        }
    }

    func testModernHandoffExpiresWhenHandlerReturns() async throws {
        let fixture = URLInteractionTransport(modern: true, params: params(id: nil))
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
        let capture = URLHandoffCapture()
        _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { request in
            try XCTUnwrap(request.handoffAuthority).commit {}
            await capture.record(request.handoffAuthority)
            return .result(.object(["action": .string("decline")]))
        }
        do { try await capture.attempt(); XCTFail("Completed interaction must not permit a late handoff") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await client.close()
    }

    func testStdioServerCancellationRevokesHandoffBeforeLateHandlerReturns() async throws {
        let script = """
        import json,sys,time
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':900,'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'id-1'}}),flush=True)
                time.sleep(0.3)
                print(json.dumps({'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':900}}),flush=True)
                time.sleep(0.1)
                out={'result':{'content':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsLegacyStdioForm: true, supportsElicitationURL: true)
        let capture = URLHandoffCapture(), gate = URLInteractionGate()
        let task = Task {
            try await client.callTool(name: "fixture", arguments: .object([:]), authority: .init()) { request in
                try XCTUnwrap(request.handoffAuthority).commit {}
                await capture.record(request.handoffAuthority)
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            }
        }
        defer { task.cancel(); Task { await gate.open(); await client.close() } }
        for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        _ = try await task.value
        do { try await capture.attempt(); XCTFail("Server-cancelled interaction must not permit a late handoff") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        await gate.open()
    }

    func testModernRejectsContentInURLResponseAndRevokedRetry() async throws {
        for revoke in [false, true] {
            let fixture = URLInteractionTransport(modern: true, params: params(id: nil))
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
            let fence = MCPReplyFence()
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { _ in
                    if revoke {
                        fence.invalidate()
                        return MCPServerReply.result(.object(["action": .string("accept")])).guarded(by: fence)
                    }
                    return .result(.object(["action": .string("accept"), "content": .object(["secret": .string("x")])]))
                }
                XCTFail("Invalid or revoked response must not be sent")
            } catch let error as MCPError {
                if revoke { XCTAssertEqual(error, .cancelled) }
                else if case .malformedMessage = error {} else { XCTFail("Unexpected \(error)") }
            }
            let calls = await fixture.requests.filter { $0.method == "tools/call" }
            XCTAssertEqual(calls.count, 1)
            await client.close()
        }
    }

    func testMalformedModernURLNeverReachesHandlerOrRetry() async throws {
        let fixture = URLInteractionTransport(modern: true, params: params("https://user@example.test/hidden"))
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { _ in
                XCTFail("Unsafe URL must not reach the handler")
                return .result(.object(["action": .string("accept")]))
            }
            XCTFail("Unsafe URL must fail")
        } catch let error as MCPError {
            if case .malformedMessage = error {} else { XCTFail("Unexpected \(error)") }
        }
        let calls = await fixture.requests.filter { $0.method == "tools/call" }
        XCTAssertEqual(calls.count, 1)
        await client.close()
    }

    func testLegacyRejectsInBandContentInURLResponse() async throws {
        let fixture = URLInteractionTransport(modern: false, params: params())
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: true)
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { _ in
                .result(.object(["action": .string("accept"), "content": .object(["secret": .string("x")])]))
            }
            XCTFail("In-band content must not be returned")
        } catch let error as MCPError {
            if case .malformedMessage = error {} else { XCTFail("Unexpected \(error)") }
        }
        let reply = await fixture.legacyReply
        XCTAssertNil(reply)
        await client.close()
    }

    func testLegacyRejectsURLWhenNotEnabledOrMissingID() async throws {
        for enabled in [false, true] {
            for includeID in [false, true] {
                let fixture = URLInteractionTransport(modern: false, params: params(id: includeID ? .string("one") : nil))
                let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true, supportsElicitationURL: enabled)
                _ = try await client.callTool(name: "example", arguments: .object([:]), authority: .init()) { _ in
                    XCTAssertTrue(enabled && includeID)
                    return .result(.object(["action": .string("decline")]))
                }
                let received = await fixture.legacyReply
                let reply = try XCTUnwrap(received)
                switch reply.payload {
                case .result(let value): XCTAssertTrue(enabled && includeID); XCTAssertEqual(value, .object(["action": .string("decline")]))
                case .error(let error): XCTAssertFalse(enabled && includeID); XCTAssertEqual(error.code, -32602)
                }
                await client.close()
            }
        }
    }

    func testRealStdioCarriesURLInteractionInBothProtocolVersions() async throws {
        for modern in [false, true] {
            let script = """
            import json,sys
            modern = \(modern ? "True" : "False")
            pending = None
            for line in sys.stdin:
                r=json.loads(line); m=r.get('method'); p=r.get('params',{})
                if m=='server/discover':
                    if modern:
                        caps=p['_meta']['io.modelcontextprotocol/clientCapabilities']['elicitation']
                        if 'url' not in caps: sys.exit(21)
                        out={'result':{'supportedVersions':['2026-07-28']}}
                    else: out={'error':{'code':-32601,'message':'legacy'}}
                elif m=='initialize':
                    if 'url' not in p['capabilities']['elicitation']: sys.exit(22)
                    out={'result':{'protocolVersion':'2025-11-25'}}
                elif m=='tools/call' and modern and 'inputResponses' not in p:
                    out={'result':{'resultType':'input_required','requestState':'opaque','inputRequests':{'web':{'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a'}}}}}
                elif m=='tools/call' and modern:
                    if p.get('requestState')!='opaque' or p.get('inputResponses')!={'web':{'action':'accept'}}: sys.exit(23)
                    out={'result':{'resultType':'complete','content':[{'type':'text','text':'done'}]}}
                elif m=='tools/call':
                    pending=r['id']; print(json.dumps({'jsonrpc':'2.0','id':900,'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'id-1'}}),flush=True); continue
                elif m is None and r.get('id')==900:
                    if r.get('result')!={'action':'decline'}: sys.exit(24)
                    print(json.dumps({'jsonrpc':'2.0','id':pending,'result':{'content':[{'type':'text','text':'done'}]}}),flush=True); continue
                else: continue
                print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
            """
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
            let client = MCPClient(serverIdentifier: "fixture", transport: transport,
                                   supportsModernStdioForm: true, supportsLegacyStdioForm: true,
                                   supportsElicitationURL: true)
            let capture = URLHandoffCapture()
            let result = try await client.callTool(name: "fixture", arguments: .object([:]), authority: .init()) { request in
                let value = try MCPElicitationURL(params: request.params, requiresElicitationID: !modern)
                XCTAssertEqual(value.host, "login.example.test")
                try XCTUnwrap(request.handoffAuthority).commit {}
                await capture.record(request.handoffAuthority)
                return .result(.object(["action": .string(modern ? "accept" : "decline")]))
            }
            XCTAssertEqual(result.content.first?.text, "done")
            do { try await capture.attempt(); XCTFail("Completed interaction must reject a late handoff") }
            catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
            await client.close()
        }
    }
}
