import Foundation
import XCTest
@testable import FiliconMCP

private func interactionRequest() throws -> MCPServerRequest {
    try JSONDecoder().decode(MCPServerRequest.self, from: Data(#"{"jsonrpc":"2.0","id":"request-1","method":"elicitation/create","params":{}}"#.utf8))
}

private actor RoutingTransport: MCPInteractiveTransport {
    private(set) var initialization: MCPJSONValue?
    private(set) var answers = 0
    private(set) var interactionTimeout: Duration?
    private(set) var unscopedReply: MCPServerReply?
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        if request.method == "initialize" {
            initialization = request.params
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)]))
        }
        if request.method == "tools/call" { return .init(id: request.id, result: .object(["content": .array([])])) }
        throw MCPError.unavailable("Unexpected request")
    }
    func request(_ request: MCPRPCRequest, timeout: Duration,
                 serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        if request.method == "initialize" { return try await self.request(request, timeout: timeout) }
        if request.method == "tools/list" {
            unscopedReply = try await serverRequestHandler(interactionRequest())
            return .init(id: request.id, result: .object(["tools": .array([])]))
        }
        _ = try await serverRequestHandler(interactionRequest())
        answers += 1
        interactionTimeout = timeout
        return .init(id: request.id, result: .object(["content": .array([])]))
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async {}
}

private actor RoutingConnection: MCPInteractiveConnection, MCPGuardedConnection {
    private(set) var answers = 0
    private(set) var closes = 0
    private let beforeCommit: RoutingGate?
    private let afterCommit: RoutingGate?
    init(beforeCommit: RoutingGate? = nil, afterCommit: RoutingGate? = nil) {
        self.beforeCommit = beforeCommit; self.afterCommit = afterCommit
    }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] {
        [.init(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))]
    }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult {
        throw MCPError.unavailable("Expected an interactive call")
    }
    func callTool(name: String, arguments: MCPJSONValue,
                  serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPToolResult {
        let reply = try await serverRequestHandler(interactionRequest())
        if let beforeCommit { await beforeCommit.wait() }
        try reply.authority.commit { answers += 1 }
        if let afterCommit { await afterCommit.wait() }
        return .init(content: [])
    }
    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        try authority.commit {}
        guard let serverRequestHandler else { return try await callTool(name: name, arguments: arguments) }
        return try await callTool(name: name, arguments: arguments, serverRequestHandler: serverRequestHandler)
    }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async { closes += 1 }
}

private struct RoutingFactory: MCPConnectionFactory {
    let connection: RoutingConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private actor RoutingGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

final class MCPInteractionRoutingTests: XCTestCase {
    private func config() throws -> MCPServerConfig {
        try MCPServerConfig(identifier: "mail", displayName: "Mail", transport: .streamableHTTP(
            url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))
    }
    private func wait(_ gate: RoutingGate) async throws {
        for _ in 0..<500 { if await gate.entered { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Handler did not begin")
    }

    func testExplicitlyEnabledClientAdvertisesAndRoutesFormInteraction() async throws {
        let transport = RoutingTransport()
        let client = MCPClient(serverIdentifier: "mail", transport: transport, supportsElicitationForm: true)
        let result = try await client.callTool(name: "send", arguments: .object([:])) { request in
            XCTAssertEqual(request.id, .string("request-1"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertTrue(result.content.isEmpty)
        let initParams = await transport.initialization, count = await transport.answers
        let timeout = await transport.interactionTimeout
        XCTAssertEqual(initParams?.objectValue?["capabilities"]?.objectValue?["elicitation"]?.objectValue?["form"], .object([:]))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(timeout, .seconds(600))
    }

    func testDefaultClientDoesNotEnableInteractions() async throws {
        let transport = RoutingTransport()
        let client = MCPClient(serverIdentifier: "mail", transport: transport)
        _ = try await client.callTool(name: "send", arguments: .object([:])) { _ in
            XCTFail("A disabled client must not invoke the handler")
            return .result(.null)
        }
        let params = await transport.initialization
        XCTAssertNil(params?.objectValue?["capabilities"]?.objectValue?["elicitation"])
    }

    func testDefaultFactoryEnablesFormForCompatibleHTTP() async throws {
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "fixture" })
        let http = try MCPServerConfig(identifier: "http", displayName: "HTTP",
            transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))
        let stdio = try MCPServerConfig(identifier: "stdio", displayName: "Stdio",
            transport: .stdio(executable: "/usr/bin/false", arguments: [], environmentReferences: [:], workingDirectory: nil))
        let legacy = try MCPServerConfig(identifier: "legacy", displayName: "Legacy",
            transport: .legacySSE(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))
        let httpConnection = try await factory.connection(for: http)
        let stdioConnection = try await factory.connection(for: stdio)
        let legacyConnection = try await factory.connection(for: legacy)
        let httpClient = try XCTUnwrap(httpConnection as? MCPClient)
        let stdioClient = try XCTUnwrap(stdioConnection as? MCPClient)
        let legacyClient = try XCTUnwrap(legacyConnection as? MCPClient)
        let supportsHTTP = await httpClient.supportsElicitationForm
        let supportsStdio = await stdioClient.supportsElicitationForm
        let supportsLegacy = await legacyClient.supportsElicitationForm
        XCTAssertTrue(supportsHTTP); XCTAssertFalse(supportsStdio); XCTAssertTrue(supportsLegacy)
    }

    func testUnscopedFormRequestIsCancelledWithoutPromptingAnotherCall() async throws {
        let transport = RoutingTransport()
        let client = MCPClient(serverIdentifier: "mail", transport: transport, supportsElicitationForm: true)
        let tools = try await client.listTools()
        XCTAssertTrue(tools.isEmpty)
        let reply = await transport.unscopedReply
        guard case .result(let value) = reply?.payload else { return XCTFail("Expected a cancellation response") }
        XCTAssertEqual(value.objectValue?["action"], .string("cancel"))
    }

    func testRemovingServerWhileUserDecidesSuppressesReply() async throws {
        let connection = RoutingConnection(), gate = RoutingGate()
        let service = MCPService(factory: RoutingFactory(connection: connection))
        try await service.replaceConfigs([config()])
        let task = Task {
            try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in
                await gate.wait(); return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await wait(gate)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await task.value; XCTFail("Removed server must not receive a reply") } catch {}
        let answers = await connection.answers
        XCTAssertEqual(answers, 0)
    }

    func testRevokingConversationWhileUserDecidesSuppressesReply() async throws {
        let connection = RoutingConnection(), gate = RoutingGate()
        let service = MCPService(factory: RoutingFactory(connection: connection))
        try await service.replaceConfigs([config()])
        let authorization = MCPAuthorizationCoordinator(), dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let descriptor = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        let preparation = await authorization.prepare(target: target, descriptor: descriptor, policy: .init())
        guard case .approvalRequired(let request) = preparation else { return XCTFail("Expected approval") }
        let resolved = try await authorization.resolve(requestID: request.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let task = Task {
            try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in
                await gate.wait(); return .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await wait(gate)
        await authorization.advanceGeneration(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation")
        await gate.release()
        do { _ = try await task.value; XCTFail("Revoked conversation must not receive a reply") }
        catch let error as MCPAuthorizationError { XCTAssertEqual(error, .staleGeneration) }
        let answers = await connection.answers
        XCTAssertEqual(answers, 0)
    }

    func testAbortingOneHTTPInteractionDoesNotCloseTheSharedConnection() async throws {
        for error in [MCPAuthorizationError.requestCancelled as any Error, MCPError.cancelled, MCPError.timeout] {
            let connection = RoutingConnection()
            let service = MCPService(factory: RoutingFactory(connection: connection))
            try await service.replaceConfigs([config()])
            do {
                _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in throw error }
                XCTFail("The affected call must fail")
            } catch {}
            let closes = await connection.closes
            XCTAssertEqual(closes, 0, "A call-local abort must not close the HTTP connection")
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in
                .result(.object(["action": .string("decline")]))
            }
            let answers = await connection.answers
            XCTAssertEqual(answers, 1)
        }
    }

    func testStdioCancellationStillClosesItsConnection() async throws {
        let connection = RoutingConnection()
        let service = MCPService(factory: RoutingFactory(connection: connection))
        let config = try MCPServerConfig(identifier: "mail", displayName: "Mail", transport: .stdio(
            executable: "/usr/bin/false", arguments: [], environmentReferences: [:], workingDirectory: nil))
        try await service.replaceConfigs([config])
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in throw MCPError.cancelled }
            XCTFail("The affected call must fail")
        } catch {}
        let closes = await connection.closes
        XCTAssertEqual(closes, 1)
    }

    func testRevocationAfterHandlerReturnsPreventsReplyCommit() async throws {
        let gate = RoutingGate(), connection = RoutingConnection(beforeCommit: gate)
        let service = MCPService(factory: RoutingFactory(connection: connection))
        try await service.replaceConfigs([config()])
        let authorization = MCPAuthorizationCoordinator(), dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let descriptor = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: descriptor, policy: .init()) else { return XCTFail("Expected approval") }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let task = Task {
            try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in
                .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await wait(gate)
        await authorization.advanceGeneration(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation")
        await gate.release()
        do { _ = try await task.value; XCTFail("Revoked reply must not commit") } catch {}
        let answers = await connection.answers
        XCTAssertEqual(answers, 0)
    }

    func testServerRemovalAfterHandlerReturnsPreventsReplyCommit() async throws {
        let gate = RoutingGate(), connection = RoutingConnection(beforeCommit: gate)
        let service = MCPService(factory: RoutingFactory(connection: connection))
        try await service.replaceConfigs([config()])
        let task = Task {
            try await service.callTool(server: "mail", name: "send", arguments: .object([:])) { _ in
                .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await wait(gate)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await task.value; XCTFail("Removed server must not receive reply") } catch {}
        let answers = await connection.answers
        XCTAssertEqual(answers, 0)
    }

    func testOldCatalogVersionCannotDispatchAfterConfigurationChangesAndReturns() async throws {
        let connection = RoutingConnection()
        let service = MCPService(factory: RoutingFactory(connection: connection))
        let original = try config()
        let changed = try MCPServerConfig(identifier: "mail", displayName: "Changed", transport: .streamableHTTP(
            url: URL(string: "https://example.test/other")!, headerReferences: [:]))
        try await service.replaceConfigs([original])
        let oldCatalog = await service.catalog()
        let oldVersion = try XCTUnwrap(oldCatalog.configurationVersions["mail"])
        try await service.replaceConfigs([changed])
        try await service.replaceConfigs([original])
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), expectedConfigurationVersion: oldVersion) { _ in
                .result(.object(["action": .string("accept")]))
            }
            XCTFail("Old catalog must not authorize the recreated server")
        } catch let error as MCPError {
            XCTAssertEqual(error, .unavailable("MCP settings or tool catalog changed. Refresh and approve it again."))
        }
        let before = await connection.answers
        XCTAssertEqual(before, 0)
        let current = await service.catalog()
        let newVersion = try XCTUnwrap(current.configurationVersions["mail"])
        XCTAssertNotEqual(newVersion, oldVersion)
        _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), expectedConfigurationVersion: newVersion) { _ in
            .result(.object(["action": .string("decline")]))
        }
        let after = await connection.answers
        XCTAssertEqual(after, 1)
    }

    func testRevocationAfterCommitSuppressesLateToolResultButCannotUndoReply() async throws {
        let gate = RoutingGate(), connection = RoutingConnection(afterCommit: gate)
        let service = MCPService(factory: RoutingFactory(connection: connection))
        try await service.replaceConfigs([config()])
        let authorization = MCPAuthorizationCoordinator(), dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation", toolName: "send", arguments: arguments)
        let descriptor = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: descriptor, policy: .init()) else { return XCTFail("Expected approval") }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let task = Task {
            try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt) { _ in
                .result(.object(["action": .string("accept")]))
            }
        }
        defer { task.cancel(); Task { await gate.release() } }
        try await wait(gate)
        await authorization.advanceGeneration(serverIdentifier: "mail", accountIdentifier: "account", conversationIdentifier: "conversation")
        await gate.release()
        do { _ = try await task.value; XCTFail("Late result must not be returned") }
        catch let error as MCPError { XCTAssertTrue(error.localizedDescription.contains("remote outcome may be unknown")) }
        let answers = await connection.answers
        XCTAssertEqual(answers, 1, "The already-started remote reply cannot be recalled")
    }
}
