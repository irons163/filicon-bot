import Foundation
import XCTest
@testable import FiliconMCP

private actor ToolStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private var released = false
    func wait() async {
        entered = true
        if !released { await withCheckedContinuation { continuation = $0 } }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor ToolHeaderGate {
    let gate = ToolStartGate()
    private var shouldPause = false
    func pauseNext() { shouldPause = true }
    func resolve() async -> String {
        if shouldPause { shouldPause = false; await gate.wait() }
        return "synthetic"
    }
}

private actor ToolStartHTTPFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let gate: ToolStartGate
    let afterStart: ToolStartGate?
    private(set) var toolStarts = 0
    private(set) var notificationStarts = 0
    init(gate: ToolStartGate, afterStart: ToolStartGate? = nil) { self.gate = gate; self.afterStart = afterStart }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await handle(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await handle(request)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        if object["method"] as? String != "tools/call" { try authority.commit {} }
        return try await handle(request, authority: authority)
    }
    private func handle(_ request: URLRequest, authority: MCPReplyAuthority? = nil) async throws -> MCPHTTPResponse {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String)
        let id = object["id"] as? Int ?? 0
        let result: String
        switch method {
        case "server/discover": return response(status: 400, body: "{}")
        case "initialize": result = #"{"protocolVersion":"2025-11-25"}"#
        case "notifications/initialized":
            notificationStarts += 1
            return response(status: 202, body: "")
        case "tools/list": result = #"{"tools":[{"name":"send","inputSchema":{"type":"object"}}]}"#
        case "tools/call":
            await gate.wait()
            try (authority ?? MCPReplyAuthority()).commit { toolStarts += 1 }
            if let afterStart { await afterStart.wait() }
            result = #"{"content":[{"type":"text","text":"sent"}]}"#
        default: throw MCPError.unavailable("Unexpected fixture method")
        }
        return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}")
    }
    private func response(status: Int, body: String) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status,
            httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
    }
}

private struct ToolStartFactory: MCPConnectionFactory {
    let fixture: ToolStartHTTPFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        return MCPClient(serverIdentifier: config.identifier, transport: transport, supportsElicitationForm: true)
    }
}

private actor LateSessionFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let gate: ToolStartGate
    private(set) var listSession: String?
    init(gate: ToolStartGate) { self.gate = gate }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await respond(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await respond(request)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        await gate.wait()
        try onEvent?(Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8))
        throw MCPError.unavailable("Expected stale notification to be rejected")
    }
    private func respond(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let id = object["id"] as? Int ?? 0
        let method = object["method"] as? String
        if method == "initialize" {
            let name = id == 1 ? "old-session" : "new-session"
            let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "MCP-Session-Id": name])!
            return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}".utf8), response: response)
        }
        listSession = request.value(forHTTPHeaderField: "MCP-Session-Id")
        let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"])!
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[]}}".utf8), response: response)
    }
}

private actor ReorderedInitializationFixture: MCPHTTPDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let gate: ToolStartGate
    private(set) var listSession: String?
    init(gate: ToolStartGate) { self.gate = gate }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let id = object["id"] as? Int ?? 0
        let method = object["method"] as? String
        let response: HTTPURLResponse, result: String
        if method == "initialize" {
            if id == 1 { await gate.wait() }
            let session = id == 1 ? "old-session" : "new-session"
            response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "MCP-Session-Id": session])!
            result = #"{"protocolVersion":"2025-11-25"}"#
        } else {
            listSession = request.value(forHTTPHeaderField: "MCP-Session-Id")
            response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"])!
            result = #"{"tools":[]}"#
        }
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}".utf8), response: response)
    }
}

private actor ExpiredSessionFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let toolGate: ToolStartGate
    private(set) var toolStarts = 0
    init(toolGate: ToolStartGate) { self.toolGate = toolGate }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await handle(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await handle(request)
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try await handle(request, authority: authority)
    }
    private func handle(_ request: URLRequest, authority: MCPReplyAuthority? = nil) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String), id = object["id"] as? Int ?? 0
        if method == "tools/call" {
            await toolGate.wait()
            try (authority ?? MCPReplyAuthority()).commit { toolStarts += 1 }
        }
        let status = method == "tools/list" || method == "notifications/initialized" ? 404 : 200
        let headers = method == "initialize" ? ["Content-Type": "application/json", "MCP-Session-Id": "expired"] : ["Content-Type": "application/json"]
        let result = method == "initialize" ? #"{"protocolVersion":"2025-11-25"}"# : #"{"content":[]}"#
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}".utf8),
                     response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

private actor LateExpiredSessionFixture: MCPHTTPDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    let gate: ToolStartGate
    init(gate: ToolStartGate) { self.gate = gate }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String), id = object["id"] as? Int ?? 0
        let expired = request.value(forHTTPHeaderField: "MCP-Session-Id") == "session-1"
        if method == "tools/list" && expired { await gate.wait() }
        let headers = method == "initialize" ? ["Content-Type": "application/json", "MCP-Session-Id": "session-\(id)"] : ["Content-Type": "application/json"]
        let result = method == "initialize" ? #"{"protocolVersion":"2025-11-25"}"# : #"{"tools":[]}"#
        return .init(data: Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}".utf8),
                     response: HTTPURLResponse(url: endpoint, statusCode: expired ? 404 : 200, httpVersion: nil, headerFields: headers)!)
    }
}

private struct NoninteractiveToolStartFactory: MCPConnectionFactory {
    let fixture: ToolStartHTTPFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        return MCPClient(serverIdentifier: config.identifier, transport: transport)
    }
}

private struct UnguardedHTTPFixture: MCPHTTPEventDataLoading {
    let base: ToolStartHTTPFixture
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try await base.load(request) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await base.load(request, onEvent: onEvent)
    }
}

private struct UnguardedToolStartFactory: MCPConnectionFactory {
    let fixture: ToolStartHTTPFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: UnguardedHTTPFixture(base: fixture))
        return MCPClient(serverIdentifier: config.identifier, transport: transport, supportsElicitationForm: true)
    }
}

private actor UnguardedToolConnection: MCPConnection {
    private(set) var starts = 0
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] {
        [.init(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))]
    }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult {
        starts += 1; return .init(content: [])
    }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async {}
}

private struct UnguardedConnectionFactory: MCPConnectionFactory {
    let connection: UnguardedToolConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

final class MCPToolStartAuthorityTests: XCTestCase {
    func testLateExpiredSessionResponseCannotCloseReplacementSession() async throws {
        let gate = ToolStartGate(), fixture = LateExpiredSessionFixture(gate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let old = Task { try await transport.request(.init(id: 2, method: "tools/list")) }
        defer { old.cancel(); Task { await gate.release() } }
        try await wait(gate)
        _ = try await transport.request(.init(id: 3, method: "initialize"))
        await gate.release()
        do { _ = try await old.value; XCTFail("Superseded request must fail") }
        catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        let current = try await transport.request(.init(id: 4, method: "tools/list"))
        XCTAssertEqual(current.id, 4)
    }

    func testStateless404DoesNotExpireTransport() async throws {
        let fixture = ExpiredSessionFixture(toolGate: ToolStartGate())
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        do { _ = try await transport.request(.init(id: 1, method: "tools/list")); XCTFail("404 must fail") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        let initialized = try await transport.request(.init(id: 2, method: "initialize"))
        XCTAssertEqual(initialized.id, 2)
    }
    func testExpiredSessionStopsConcurrentPendingToolBeforeSend() async throws {
        let gate = ToolStartGate(), fixture = ExpiredSessionFixture(toolGate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5),
                                                      authority: MCPReplyAuthority(), serverRequestHandler: nil) }
        defer { call.cancel(); Task { await gate.release() } }
        try await wait(gate)
        do { _ = try await transport.request(.init(id: 3, method: "tools/list")); XCTFail("Expired session must fail") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        await gate.release()
        do { _ = try await call.value; XCTFail("Expired session cannot start a pending tool") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testExpiredSessionNotificationClosesTransport() async throws {
        let fixture = ExpiredSessionFixture(toolGate: ToolStartGate())
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        do { try await transport.notify(.init(method: "notifications/initialized")); XCTFail("Expired session must fail") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
        do { _ = try await transport.request(.init(id: 2, method: "initialize")); XCTFail("Expired transport must be replaced") }
        catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
    }
    func testReinitializationWhileResolvingHeadersPreventsOldNotification() async throws {
        let toolGate = ToolStartGate(), headers = ToolHeaderGate()
        let fixture = ToolStartHTTPFixture(gate: toolGate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["X-Fixture": "key"],
            secretResolver: { _ in await headers.resolve() }, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        await headers.pauseNext()
        let notification = Task { try await transport.notify(.init(method: "notifications/initialized")) }
        defer { notification.cancel(); Task { await headers.gate.release() } }
        try await wait(headers.gate)
        _ = try await transport.request(.init(id: 2, method: "initialize"))
        await headers.gate.release()
        do { try await notification.value; XCTFail("Old session must not send a notification") } catch {}
        let starts = await fixture.notificationStarts
        XCTAssertEqual(starts, 0)
    }

    func testLateInitializationCannotOverwriteNewSession() async throws {
        let gate = ToolStartGate(), fixture = ReorderedInitializationFixture(gate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        let old = Task { try await transport.request(.init(id: 1, method: "initialize")) }
        defer { old.cancel(); Task { await gate.release() } }
        try await wait(gate)
        _ = try await transport.request(.init(id: 2, method: "initialize"))
        await gate.release()
        do { _ = try await old.value; XCTFail("Superseded initialization must fail") }
        catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        _ = try await transport.request(.init(id: 3, method: "tools/list"))
        let session = await fixture.listSession
        XCTAssertEqual(session, "new-session")
    }

    func testOldSessionNotificationCannotCloseNewSession() async throws {
        let gate = ToolStartGate(), fixture = LateSessionFixture(gate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        let old = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5),
            authority: MCPReplyAuthority(), serverRequestHandler: nil) }
        defer { old.cancel(); Task { await gate.release() } }
        try await wait(gate)
        _ = try await transport.request(.init(id: 3, method: "initialize"))
        await gate.release()
        do { _ = try await old.value; XCTFail("Old session must not complete") }
        catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        let response = try await transport.request(.init(id: 4, method: "tools/list"))
        XCTAssertEqual(response.id, 4)
        let session = await fixture.listSession
        XCTAssertEqual(session, "new-session")
    }

    func testReinitializationWhileResolvingHeadersPreventsOldToolSend() async throws {
        let toolGate = ToolStartGate(), headers = ToolHeaderGate()
        await toolGate.release()
        let fixture = ToolStartHTTPFixture(gate: toolGate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, headerReferences: ["X-Fixture": "key"],
            secretResolver: { _ in await headers.resolve() }, loader: fixture)
        _ = try await transport.request(.init(id: 1, method: "initialize"))
        await headers.pauseNext()
        let call = Task { try await transport.request(.init(id: 2, method: "tools/call"), timeout: .seconds(5),
            authority: MCPReplyAuthority(), serverRequestHandler: nil) }
        defer { call.cancel(); Task { await headers.gate.release() } }
        try await wait(headers.gate)
        _ = try await transport.request(.init(id: 3, method: "initialize"))
        await headers.gate.release()
        do { _ = try await call.value; XCTFail("A previous session must not start its tool") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testRevokedAuthorityNeverSendsToolToDefaultStdioChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-stdio-authority-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("tool-started")
        let script = """
        import json,sys
        for line in sys.stdin:
            message = json.loads(line)
            method = message.get('method')
            if 'id' not in message: continue
            if method == 'initialize': result = {'protocolVersion':'2025-11-25'}
            elif method == 'tools/list': result = {'tools':[{'name':'send','inputSchema':{'type':'object'}}]}
            elif method == 'tools/call':
                open(sys.argv[1], 'w').write('started')
                result = {'content':[]}
            else: raise RuntimeError('unexpected method')
            print(json.dumps({'jsonrpc':'2.0','id':message['id'],'result':result}), flush=True)
        """
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "fixture" }))
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path], environmentReferences: [:], workingDirectory: nil))])
        let catalog = await service.catalog()
        XCTAssertEqual(catalog.tools.map(\.name), ["send"])
        let version = try XCTUnwrap(catalog.configurationVersions["mail"])
        let fence = MCPReplyFence(); fence.invalidate()
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]),
                                           expectedConfigurationVersion: version, authority: MCPReplyAuthority().adding(fence))
            XCTFail("Revoked authority must not start the tool")
        } catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        await service.disconnectAll()
    }

    func testAuthorizedToolRunsThroughDefaultStdioConnection() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            message = json.loads(line)
            method = message.get('method')
            if 'id' not in message: continue
            if method == 'initialize': result = {'protocolVersion':'2025-11-25'}
            elif method == 'tools/list': result = {'tools':[{'name':'send','inputSchema':{'type':'object'}}]}
            elif method == 'tools/call': result = {'content':[{'type':'text','text':'sent'}]}
            else: raise RuntimeError('unexpected method')
            print(json.dumps({'jsonrpc':'2.0','id':message['id'],'result':result}), flush=True)
        """
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "fixture" })
        let service = MCPService(factory: factory)
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))])
        let catalog = await service.catalog()
        let tool = try XCTUnwrap(catalog.tools.first), version = try XCTUnwrap(catalog.configurationVersions["mail"])
        let authorization = MCPAuthorizationCoordinator(), dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "work",
            conversationIdentifier: "conversation", toolName: "send", arguments: arguments, configurationVersion: version)
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let result = try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt,
                                                    expectedConfigurationVersion: version) { _ in
            XCTFail("Stdio interactions are not enabled")
            return .result(.object([:]))
        }
        XCTAssertEqual(result.content.first?.text, "sent")
        await service.disconnectAll()
    }

    func testCancellationFencesNoninteractiveServiceCallBeforeSend() async throws {
        let gate = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate)
        let service = MCPService(factory: NoninteractiveToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        let call = Task { try await service.callTool(server: "mail", name: "send", arguments: .object([:])) }
        defer { call.cancel(); Task { await gate.release() } }
        try await wait(gate)
        call.cancel()
        await gate.release()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testCallerCancellationBeforeToolSendPreventsLateRemoteStart() async throws {
        let gate = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate)
        let service = MCPService(factory: ToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "work",
            conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let tool = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let call = Task { try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in .result(.object([:])) } }
        defer { call.cancel(); Task { await gate.release() } }
        try await wait(gate)
        call.cancel()
        do { _ = try await call.value; XCTFail("Cancelled call must fail") } catch {}
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testRevocationAfterToolStartSuppressesResultButCannotUndoRemoteStart() async throws {
        let gate = ToolStartGate(), after = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate, afterStart: after)
        await gate.release()
        let service = MCPService(factory: ToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "work",
            conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let tool = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let call = Task { try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in .result(.object([:])) } }
        defer { call.cancel(); Task { await after.release() } }
        try await wait(after)
        await authorization.advanceGeneration(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: "conversation")
        await after.release()
        do { _ = try await call.value; XCTFail("Late result must not be returned") }
        catch { XCTAssertTrue(error.localizedDescription.contains("remote outcome may be unknown")) }
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 1)
    }

    func testUnguardedCustomConnectionCannotStartAuthorizedTool() async throws {
        let connection = UnguardedToolConnection()
        let service = MCPService(factory: UnguardedConnectionFactory(connection: connection))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), authority: .init())
            XCTFail("An unguarded connection must not start an authorized tool")
        } catch let error as MCPError {
            guard case .capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let starts = await connection.starts
        XCTAssertEqual(starts, 0)
    }

    func testUnguardedCustomLoaderCannotStartAuthorizedTool() async throws {
        let gate = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate)
        let service = MCPService(factory: UnguardedToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), authority: .init()) { _ in
                .result(.object([:]))
            }
            XCTFail("An unguarded loader must not start an authorized tool")
        } catch let error as MCPError {
            guard case .capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let entered = await gate.entered, starts = await fixture.toolStarts
        XCTAssertFalse(entered); XCTAssertEqual(starts, 0)
    }

    func testRevokedStdioWriteWaitingBehindAnotherLineNeverStarts() async throws {
        let pipe = Pipe(), writer = try MCPStdioWriter(fileHandle: pipe.fileHandleForWriting)
        let firstData = Data(repeating: 0x61, count: 1_000_000)
        let first = Task { try await writer.write(firstData) }
        let head = try await Task.detached { try pipe.fileHandleForReading.read(upToCount: 1) }.value
        XCTAssertEqual(head, Data([0x61]))
        let fence = MCPReplyFence()
        let second = Task { try await writer.write(Data("second\n".utf8), authority: MCPReplyAuthority().adding(fence)) }
        fence.invalidate()
        let rest = Task.detached { try pipe.fileHandleForReading.readToEnd() ?? Data() }
        try await first.value
        do { try await second.value; XCTFail("Revoked queued write must not start") }
        catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        writer.close(); pipe.fileHandleForWriting.closeFile()
        let received = try await rest.value
        XCTAssertEqual((head ?? Data()) + received, firstData)
        pipe.fileHandleForReading.closeFile()
    }

    func testCancellingQueuedStdioWriteDoesNotCloseActiveWriter() async throws {
        let pipe = Pipe(), writer = try MCPStdioWriter(fileHandle: pipe.fileHandleForWriting)
        let firstData = Data(repeating: 0x61, count: 1_000_000)
        let first = Task { try await writer.write(firstData) }
        let head = try await Task.detached { try pipe.fileHandleForReading.read(upToCount: 1) }.value
        XCTAssertEqual(head, Data([0x61]))
        let second = Task { try await writer.write(Data("cancelled\n".utf8)) }
        second.cancel()
        do { try await second.value; XCTFail("The queued write must be cancelled") } catch {}
        XCTAssertFalse(writer.isClosed)
        let rest = Task.detached { try pipe.fileHandleForReading.readToEnd() ?? Data() }
        try await first.value
        try await writer.write(Data("later\n".utf8))
        writer.close(); pipe.fileHandleForWriting.closeFile()
        let received = try await rest.value
        XCTAssertEqual((head ?? Data()) + received, firstData + Data("later\n".utf8))
        pipe.fileHandleForReading.closeFile()
    }

    private func wait(_ gate: ToolStartGate) async throws {
        for _ in 0..<500 { if await gate.entered { return }; try await Task.sleep(for: .milliseconds(5)) }
        XCTFail("Tool send did not reach the controlled boundary")
    }

    private func config() throws -> MCPServerConfig {
        try .init(identifier: "mail", displayName: "Mail", transport: .streamableHTTP(
            url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))
    }

    func testRevocationBeforeToolSendPreventsRemoteStart() async throws {
        let gate = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate)
        let service = MCPService(factory: ToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "work",
            conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let tool = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let call = Task { try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in .result(.object([:])) } }
        defer { call.cancel(); Task { await gate.release() } }
        try await wait(gate)
        await authorization.advanceGeneration(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: "conversation")
        await gate.release()
        do { _ = try await call.value; XCTFail("Revoked tool must not start") } catch {}
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }

    func testServerRemovalBeforeToolSendPreventsRemoteStart() async throws {
        let gate = ToolStartGate(), fixture = ToolStartHTTPFixture(gate: gate)
        let service = MCPService(factory: ToolStartFactory(fixture: fixture))
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        let call = Task { try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in .result(.object([:])) } }
        defer { call.cancel(); Task { await gate.release() } }
        try await wait(gate)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await call.value; XCTFail("Removed server must not start the tool") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        let starts = await fixture.toolStarts
        XCTAssertEqual(starts, 0)
    }
}
