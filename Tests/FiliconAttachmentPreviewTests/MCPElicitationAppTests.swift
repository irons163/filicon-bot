import AppKit
import SwiftUI
import Testing
import Vision
import FiliconDomain
import FiliconMCP
@testable import Filicon

private actor ElicitationPresentationBox {
    private(set) var approvals: [MCPApprovalPresentation] = []
    private(set) var forms: [MCPFormPresentation] = []
    private var revision: UInt64 = 0
    func setApprovals(_ values: [MCPApprovalPresentation]) { approvals = values }
    func setForms(_ values: [MCPFormPresentation]) { forms = values }
    func setForms(revision: UInt64, values: [MCPFormPresentation]) {
        guard revision > self.revision else { return }
        self.revision = revision; forms = values
    }
}

private actor ElicitationToolStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ElicitationAppConnection: MCPInteractiveConnection, MCPGuardedConnection {
    let tool: MCPToolDescriptor
    private(set) var replies: [MCPServerReply] = []
    init(tool: MCPToolDescriptor) { self.tool = tool }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] { [tool] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { throw MCPError.unavailable("Interactive path expected") }
    func callTool(name: String, arguments: MCPJSONValue, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPToolResult {
        let request = try JSONDecoder().decode(MCPServerRequest.self, from: Data(#"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"Confirm delivery","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"]}}}"#.utf8))
        let reply = try await serverRequestHandler(request)
        try reply.authority.commit { replies.append(reply) }
        return .init(content: [.init(type: "text", text: "completed")])
    }
    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        try authority.commit {}
        guard let serverRequestHandler else { throw MCPError.unavailable("Interactive path expected") }
        return try await callTool(name: name, arguments: arguments, serverRequestHandler: serverRequestHandler)
    }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async {}
}

private struct ElicitationAppFactory: MCPConnectionFactory {
    let connection: ElicitationAppConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private actor ElicitationHTTPFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://example.test/mcp")!
    private let event = #"{"jsonrpc":"2.0","id":"server-1","method":"elicitation/create","params":{"message":"Confirm delivery","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"]}}}"#
    private var waiting: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var eventHandler: (@Sendable (Data) throws -> Void)?
    private var callID = 0
    private(set) var initializationData = Data()
    private(set) var replyData = Data()
    private(set) var replySession: String?
    private(set) var toolStarts = 0
    private let beforeToolStart: ElicitationToolStartGate?
    init(beforeToolStart: ElicitationToolStartGate? = nil) { self.beforeToolStart = beforeToolStart }

    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let method = object["method"] as? String
        let id = object["id"] as? Int ?? 0
        switch method {
        case "server/discover": return response(status: 400, body: "{}")
        case "initialize":
            initializationData = body
            return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}", session: true)
        case "notifications/initialized": return response(status: 202, body: "")
        case "tools/list":
            return response(status: 200, body: "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"send\",\"inputSchema\":{\"type\":\"object\"}}]}}")
        case nil: return try handleReply(request)
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }

    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        if object["method"] as? String != "tools/call" { return try await load(request) }
        callID = try #require(object["id"] as? Int)
        eventHandler = onEvent
        try onEvent(Data(event.utf8))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting = $0 }
        } onCancel: { Task { await self.cancel() } }
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        if object["method"] as? String == "tools/call" {
            if let beforeToolStart { await beforeToolStart.wait() }
            try authority.commit { toolStarts += 1 }
        } else { try authority.commit {} }
        if let onEvent { return try await load(request, onEvent: onEvent) }
        return try await load(request)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit { try handleReply(request) }
    }
    func completeBeforeFormAnswer() throws {
        let result = "{\"jsonrpc\":\"2.0\",\"id\":\(callID),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"completed\"}]}}"
        let handler = try #require(eventHandler)
        try handler(Data(result.utf8))
        let stream = "data: \(event)\n\ndata: \(result)\n\n"
        waiting?.resume(returning: response(status: 200, body: stream, sse: true)); waiting = nil
    }
    private func handleReply(_ request: URLRequest) throws -> MCPHTTPResponse {
        replyData = try #require(request.httpBody); replySession = request.value(forHTTPHeaderField: "MCP-Session-Id")
        let stream = "data: \(event)\n\ndata: {\"jsonrpc\":\"2.0\",\"id\":\(callID),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"completed\"}]}}\n\n"
        let response = response(status: 200, body: stream, sse: true)
        waiting?.resume(returning: response); waiting = nil
        return self.response(status: 202, body: "")
    }
    private func cancel() { waiting?.resume(throwing: CancellationError()); waiting = nil }
    private func response(status: Int, body: String, session: Bool = false, sse: Bool = false) -> MCPHTTPResponse {
        var headers = ["Content-Type": sse ? "text/event-stream" : "application/json"]
        if session { headers["MCP-Session-Id"] = "synthetic-session" }
        return .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

private struct ElicitationHTTPFactory: MCPConnectionFactory {
    let fixture: ElicitationHTTPFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture)
        return MCPClient(serverIdentifier: config.identifier, transport: transport, supportsElicitationForm: true)
    }
}

private func elicitationExecutor() async throws -> (AuthorizedMCPToolExecutor, AppMCPApprovalBroker, MCPAuthorizationCoordinator, ElicitationAppConnection, ElicitationPresentationBox) {
    let tool = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil,
        inputSchema: .object([:]), annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true))
    let connection = ElicitationAppConnection(tool: tool), box = ElicitationPresentationBox()
    let service = MCPService(factory: ElicitationAppFactory(connection: connection))
    try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
        transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))])
    let catalog = await service.catalog()
    let version = try #require(catalog.configurationVersions["mail"])
    let authorization = MCPAuthorizationCoordinator()
    let broker = AppMCPApprovalBroker(onFormsChange: { _, values in Task { await box.setForms(values) } },
        onChange: { values in Task { await box.setApprovals(values) } })
    let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
        authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail",
        accountName: "Work", policy: .init(), expectedConfigurationVersion: version)
    return (executor, broker, authorization, connection, box)
}

private func waitForElicitation<T: Sendable>(_ get: () async -> T?) async throws -> T {
    for _ in 0..<500 { if let value = await get() { return value }; try await Task.sleep(for: .milliseconds(5)) }
    throw MCPError.timeout
}

@Suite("MCP server elicitation app")
struct MCPElicitationAppTests {
    @Test func legacyStdioFormIsPresentedForTheOriginalApprovedCall() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/list': out={'result':{'tools':[{'name':'send','inputSchema':{'type':'object'},'annotations':{'readOnlyHint':False,'destructiveHint':False,'openWorldHint':True}}]}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':'form','scope':'requestBound','method':'elicitation/create','params':{'message':'Confirm delivery','requestedSchema':{'type':'object','properties':{'approved':{'type':'boolean'}},'required':['approved']}}}),flush=True)
                answer=json.loads(sys.stdin.readline())
                if answer.get('result')=={'action':'accept','content':{'approved':True}}:
                    out={'result':{'content':[{'type':'text','text':'completed'}]}}
                else: out={'error':{'code':-32602,'message':'unexpected answer'}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }))
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), tool = try #require(catalog.tools.first)
        let version = try #require(catalog.configurationVersions["mail"]), box = ElicitationPresentationBox()
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker(onFormsChange: { _, values in Task { await box.setForms(values) } },
                                          onChange: { values in Task { await box.setApprovals(values) } })
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail",
            accountName: "Work", policy: .init(), expectedConfigurationVersion: version)
        let conversation = UUID()
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: conversation)) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        #expect(form.target.conversationIdentifier == conversation.uuidString)
        #expect(form.isLegacyStdioScopeInferred)
        #expect(form.serverName == "Mail" && form.accountName == "Work")
        #expect(await broker.resolveFormIfMatches(form, resolution: .submit(["approved": .bool(true)])))
        #expect(try await task.value.wireText == "completed")
    }

    @Test func legacyStdioServerCancellationDismissesThePendingForm() async throws {
        let root = TestScratch.directory.appending(path: "filicon-legacy-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let release = root.appending(path: "release")
        defer { try? Data().write(to: release); try? FileManager.default.removeItem(at: root) }
        let script = """
        import json,os,sys,time
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/list': out={'result':{'tools':[{'name':'send','inputSchema':{'type':'object'}}]}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':'form','method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                while not os.path.exists('\(release.path)'): time.sleep(0.01)
                print(json.dumps({'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':'form'}}),flush=True)
                out={'result':{'content':[{'type':'text','text':'done'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }))
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), tool = try #require(catalog.tools.first)
        let version = try #require(catalog.configurationVersions["mail"]), box = ElicitationPresentationBox()
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await box.setForms(revision: revision, values: values) } },
                                          onChange: { values in Task { await box.setApprovals(values) } })
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail",
            accountName: "Work", policy: .init(), expectedConfigurationVersion: version)
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        try Data().write(to: release)
        #expect(try await task.value.wireText == "done")
        for _ in 0..<300 {
            if await box.forms.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await box.forms.isEmpty)
        #expect(!(await broker.resolveFormIfMatches(form, resolution: .decline)))
    }
    @Test func conversationRevocationBeforeToolHandoffPreventsHTTPStart() async throws {
        let gate = ElicitationToolStartGate(), fixture = ElicitationHTTPFixture(beforeToolStart: gate)
        let box = ElicitationPresentationBox(), service = MCPService(factory: ElicitationHTTPFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))])
        let catalog = await service.catalog(), authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker(onFormsChange: { _, values in Task { await box.setForms(values) } },
            onChange: { values in Task { await box.setApprovals(values) } })
        let tool = try #require(catalog.tools.first)
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail",
            accountName: "Work", policy: .init(), expectedConfigurationVersion: try #require(catalog.configurationVersions["mail"]))
        let conversation = UUID()
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: conversation)) }
        defer { task.cancel(); Task { await gate.release() } }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        _ = try await waitForElicitation { await gate.entered ? true : nil }
        _ = await broker.cancel(conversationID: conversation)
        await gate.release()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await fixture.toolStarts == 0)
        #expect(await box.forms.isEmpty)
    }

    @Test func appApprovalAndFormReachHTTPServerWithSession() async throws {
        let fixture = ElicitationHTTPFixture(), box = ElicitationPresentationBox()
        let service = MCPService(factory: ElicitationHTTPFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))])
        let catalog = await service.catalog()
        let version = try #require(catalog.configurationVersions["mail"])
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker(onFormsChange: { _, values in Task { await box.setForms(values) } },
            onChange: { values in Task { await box.setApprovals(values) } })
        let tool = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail", accountName: "Work", policy: .init(),
            expectedConfigurationVersion: version)
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        #expect(!form.isLegacyStdioScopeInferred)
        #expect(await broker.resolveFormIfMatches(form, resolution: .submit(["approved": .bool(true)])))
        #expect(try await task.value.wireText == "completed")
        let session = await fixture.replySession
        #expect(session == "synthetic-session")
        let replyData = await fixture.replyData
        let reply = try #require(JSONSerialization.jsonObject(with: replyData) as? [String: Any])
        #expect(reply["id"] as? String == "server-1")
        #expect((reply["result"] as? [String: Any])?["action"] as? String == "accept")
        let initializationData = await fixture.initializationData
        let initialization = try #require(JSONSerialization.jsonObject(with: initializationData) as? [String: Any])
        let params = try #require(initialization["params"] as? [String: Any])
        let capabilities = try #require(params["capabilities"] as? [String: Any])
        #expect(capabilities["elicitation"] != nil)
    }

    @Test func completedHTTPCallDismissesUnansweredForm() async throws {
        let fixture = ElicitationHTTPFixture(), box = ElicitationPresentationBox()
        let service = MCPService(factory: ElicitationHTTPFactory(fixture: fixture))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .streamableHTTP(url: URL(string: "https://example.test/mcp")!, headerReferences: [:]))])
        let catalog = await service.catalog(), authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await box.setForms(revision: revision, values: values) } },
            onChange: { values in Task { await box.setApprovals(values) } })
        let tool = try #require(catalog.tools.first)
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool, accountIdentifier: "work", serverName: "Mail",
            accountName: "Work", policy: .init(), expectedConfigurationVersion: try #require(catalog.configurationVersions["mail"]))
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        try await fixture.completeBeforeFormAnswer()
        #expect(try await task.value.wireText == "completed")
        _ = try await waitForElicitation { await box.forms.isEmpty ? true : nil }
        #expect(!(await broker.resolveFormIfMatches(form, resolution: .submit(["approved": .bool(true)]))))
        let reply = try #require(JSONSerialization.jsonObject(with: await fixture.replyData) as? [String: Any])
        #expect((reply["result"] as? [String: Any])?["action"] as? String == "cancel")
    }
    @Test func humanAnswerIsValidatedAndBoundToOriginalCall() async throws {
        let (executor, broker, _, connection, box) = try await elicitationExecutor()
        let conversation = UUID()
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: conversation)) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        #expect(form.target.conversationIdentifier == conversation.uuidString)
        #expect(form.serverName == "Mail" && form.accountName == "Work")
        #expect(!(await broker.resolveFormIfMatches(form, resolution: .submit([:]))))
        #expect(await broker.resolveFormIfMatches(form, resolution: .submit(["approved": .bool(true)])))
        #expect(!(await broker.resolveFormIfMatches(form, resolution: .decline)))
        #expect(try await task.value.wireText == "completed")
        let replies = await connection.replies
        guard case .result(let value) = try #require(replies.first).payload else { Issue.record("Expected a result"); return }
        #expect(value.objectValue?["action"] == .string("accept"))
        #expect(value.objectValue?["content"] == .object(["approved": .bool(true)]))
    }

    @Test func invalidationWhileFormIsVisiblePreventsAnswer() async throws {
        let (executor, broker, authorization, connection, box) = try await elicitationExecutor()
        let conversation = UUID()
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: conversation)) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        let targets = await broker.cancel(conversationID: conversation)
        for target in targets {
            await authorization.advanceGeneration(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                                  conversationIdentifier: target.conversationIdentifier)
        }
        #expect(!(await broker.resolveFormIfMatches(form, resolution: .submit(["approved": .bool(true)]))))
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await connection.replies.isEmpty)
    }

    @Test(arguments: ["decline", "cancel"])
    func explicitDeclineAndCancelAreSentDistinctly(action: String) async throws {
        let (executor, broker, _, connection, box) = try await elicitationExecutor()
        let call = try NormalizedToolCall(id: "call", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        defer { task.cancel() }
        let approval = try await waitForElicitation { await box.approvals.first }
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        let form = try await waitForElicitation { await box.forms.first }
        #expect(await broker.resolveFormIfMatches(form, resolution: action == "decline" ? .decline : .cancel))
        _ = try await task.value
        let replies = await connection.replies
        guard case .result(let result) = try #require(replies.first).payload else { Issue.record("Expected result"); return }
        #expect(result.objectValue?["action"] == .string(action))
        #expect(result.objectValue?["content"] == nil)
    }

    @Test func excessivePendingFormsFailClosedAndAreReleasedOnInvalidation() async throws {
        let box = ElicitationPresentationBox()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in
            Task { await box.setForms(revision: revision, values: values) }
        })
        let target = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        await broker.register(target)
        let params = try JSONDecoder().decode(MCPJSONValue.self, from: Data(#"{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}"#.utf8))
        let form = try MCPElicitationForm(params: params)
        func presentation() -> MCPFormPresentation {
            .init(id: UUID(), target: target, serverName: "Mail", accountName: "Work", argumentsSummary: "{}",
                  form: form, expiresAt: Date().addingTimeInterval(60))
        }
        let tasks = (0..<20).map { _ in let value = presentation(); return Task { await broker.requestForm(value) } }
        defer { for task in tasks { task.cancel() } }
        for _ in 0..<500 {
            if await box.forms.count == 20 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard await box.forms.count == 20 else { Issue.record("Pending forms did not fill"); _ = await broker.cancelAll(); return }
        let overflow = await broker.requestForm(presentation())
        guard case .invalidated = overflow else { Issue.record("Excess requests must be refused"); return }
        _ = await broker.cancelAll()
        for task in tasks {
            guard case .invalidated = await task.value else { Issue.record("Pending form must be invalidated"); continue }
        }
    }

    @Test func cancellationBetweenTicketAndRegistrationCannotReviveReply() async throws {
        let broker = AppMCPApprovalBroker(), conversation = UUID(), other = UUID()
        let target = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let otherTarget = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: other.uuidString,
                                        toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString)
        let otherTicket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: other.uuidString)
        _ = await broker.cancel(conversationID: conversation)
        let fence = MCPReplyFence(), otherFence = MCPReplyFence()
        #expect(!(await broker.register(target, id: UUID(), fence: fence, ticket: ticket)))
        #expect(await broker.register(otherTarget, id: UUID(), fence: otherFence, ticket: otherTicket))
        #expect(throws: MCPError.cancelled) { try MCPReplyAuthority().adding(fence).commit {} }
        #expect(throws: Never.self) { try MCPReplyAuthority().adding(otherFence).commit {} }
    }

    @Test func brokerInvalidationFencesReplyBeforeAuthorizationActorAdvances() async throws {
        let broker = AppMCPApprovalBroker(), conversation = UUID()
        let target = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString)
        let fence = MCPReplyFence()
        #expect(await broker.register(target, id: UUID(), fence: fence, ticket: ticket))
        let reply = MCPServerReply.result(.object(["action": .string("accept")])).guarded(by: fence)
        _ = await broker.cancel(conversationID: conversation)
        var sent = false
        #expect(throws: MCPError.cancelled) { try reply.authority.commit { sent = true } }
        #expect(!sent)
    }

    @Test func retiringCatalogOnlyInvalidatesOldVersionsIncludingLateRegistration() async throws {
        let broker = AppMCPApprovalBroker(), conversation = UUID().uuidString
        let old = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation,
                                toolName: "send", arguments: .object([:]), generation: 0, configurationVersion: 5)
        let fresh = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation,
                                  toolName: "send", arguments: .object([:]), generation: 0, configurationVersion: 6)
        let ticket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation)
        let oldFence = MCPReplyFence(), freshFence = MCPReplyFence(), lateFence = MCPReplyFence()
        #expect(await broker.register(old, id: UUID(), fence: oldFence, ticket: ticket))
        #expect(await broker.register(fresh, id: UUID(), fence: freshFence, ticket: ticket))
        await broker.retireCatalog(serverIdentifier: "mail", through: 5)
        #expect(!(await broker.register(old, id: UUID(), fence: lateFence, ticket: ticket)))
        #expect(throws: MCPError.cancelled) { try MCPReplyAuthority().adding(oldFence).commit {} }
        #expect(throws: MCPError.cancelled) { try MCPReplyAuthority().adding(lateFence).commit {} }
        #expect(throws: Never.self) { try MCPReplyAuthority().adding(freshFence).commit {} }
    }

    @Test func cancellingOneAccountDoesNotInvalidateAnotherAccountsTicket() async throws {
        let broker = AppMCPApprovalBroker(), conversation = UUID().uuidString
        let first = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "first", conversationIdentifier: conversation,
                                  toolName: "send", arguments: .object([:]), generation: 0)
        let second = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "second", conversationIdentifier: conversation,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let firstTicket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "first", conversationIdentifier: conversation)
        let secondTicket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "second", conversationIdentifier: conversation)
        _ = await broker.cancel(serverIdentifier: "mail", accountIdentifier: "first")
        #expect(!(await broker.register(first, id: UUID(), fence: MCPReplyFence(), ticket: firstTicket)))
        #expect(await broker.register(second, id: UUID(), fence: MCPReplyFence(), ticket: secondTicket))
        let firstReply = firstTicket.protect(.result(.null)), secondReply = secondTicket.protect(.result(.null))
        #expect(throws: MCPError.cancelled) { try firstReply.authority.commit {} }
        #expect(throws: Never.self) { try secondReply.authority.commit {} }
        #expect(throws: MCPError.cancelled) { try firstTicket.authority.commit {} }
        #expect(throws: Never.self) { try secondTicket.authority.commit {} }
    }

    @Test func scopeFencesInvalidateAllMatchingRepliesTogether() async throws {
        let broker = AppMCPApprovalBroker(), conversation = UUID(), other = UUID()
        let a = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString)
        let b = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString)
        let c = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: other.uuidString)
        let first = a.protect(.result(.null)), second = b.protect(.result(.null)), unrelated = c.protect(.result(.null))
        _ = await broker.cancel(conversationID: conversation)
        #expect(throws: MCPError.cancelled) { try first.authority.commit {} }
        #expect(throws: MCPError.cancelled) { try second.authority.commit {} }
        #expect(throws: Never.self) { try unrelated.authority.commit {} }
        #expect(throws: MCPError.cancelled) { try a.authority.commit {} }
        #expect(throws: Never.self) { try c.authority.commit {} }
        _ = await broker.cancelAll()
        #expect(throws: MCPError.cancelled) { try unrelated.authority.commit {} }
        #expect(throws: MCPError.cancelled) { try c.authority.commit {} }
    }

    @Test(arguments: ["en", "zh-Hant", "ja"], [(380.0, false), (380.0, true), (650.0, false), (650.0, true)])
    @MainActor func formRendersAtNarrowAndWideSizes(language: String, variant: (Double, Bool)) async throws {
        let (width, inferred) = variant
        try await withUIAsyncRenderTurn(language: language) {
            let params = try JSONDecoder().decode(MCPJSONValue.self, from: Data(#"{"message":"Review the requested action","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"},"name":{"type":"string"},"color":{"type":"string","enum":["red","blue"]}},"required":["approved"]}}"#.utf8))
            let target = MCPCallTarget(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                       toolName: "send", arguments: .object([:]), generation: 0)
            let presentation = MCPFormPresentation(id: UUID(), target: target, serverName: "Mail", accountName: "Work",
                                                   argumentsSummary: "{}", form: try MCPElicitationForm(params: params), expiresAt: Date().addingTimeInterval(300),
                                                   isLegacyStdioScopeInferred: inferred)
            let content = MCPFormCard(presentation: presentation) { _ in }
                .environment(\.locale, Locale(identifier: language)).frame(width: width, height: 650, alignment: .top)
                .background(Color.white)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 650),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            #expect(image.width >= Int(width) && image.height >= 650)
            if width == 380 {
                let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: "/tmp/filicon-mcp-form-\(language)-\(inferred).png"))
            }
        }
    }

    @Test @MainActor func formDraftRequiresInputAndSubmitsSelectedValue() throws {
        let params = try JSONDecoder().decode(MCPJSONValue.self, from: Data(#"{"message":"Confirm","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"},"count":{"type":"integer","minimum":1}},"required":["approved","count"]}}"#.utf8))
        let draft = MCPFormDraft(form: try MCPElicitationForm(params: params))
        #expect(draft.submit() == nil)
        #expect(draft.showValidationError)
        draft.setBoolean(false, for: "approved")
        draft.setNumber("not a number", for: "count")
        #expect(draft.submit() == nil)
        draft.setNumber("2", for: "count")
        guard case .submit(let values) = try #require(draft.submit()) else { Issue.record("Expected submitted form"); return }
        #expect(values == ["approved": .bool(false), "count": .number(2)])
        #expect(!draft.showValidationError)
        draft.clear("count")
        #expect(draft.submit() == nil)
    }

    @Test @MainActor func formDraftPreservesTextChoicesAndOptionalClear() throws {
        let params = try JSONDecoder().decode(MCPJSONValue.self, from: Data(#"{"message":"Details","requestedSchema":{"type":"object","properties":{"name":{"type":"string","minLength":2},"color":{"type":"string","enum":["red","blue"]},"tags":{"type":"array","items":{"type":"string","enum":["one","two"]}}},"required":["name"]}}"#.utf8))
        let form = try MCPElicitationForm(params: params), draft = MCPFormDraft(form: form)
        draft.setText("Ada", for: "name")
        draft.setChoice("red", for: "color")
        let tags = try #require(form.fields.first { $0.name == "tags" })
        guard case .choice(let choices, true, _, _, _) = tags.kind else { Issue.record("Expected multiselect"); return }
        draft.setSelections(["two", "one"], choices: choices, for: "tags")
        guard case .submit(let values) = try #require(draft.submit()) else { Issue.record("Expected submitted form"); return }
        #expect(values == ["name": .string("Ada"), "color": .string("red"), "tags": .array([.string("one"), .string("two")])])
        draft.clear("color")
        guard case .submit(let cleared) = try #require(draft.submit()) else { Issue.record("Expected submitted form"); return }
        #expect(cleared["color"] == nil)
    }

    @Test @MainActor func nativePanelShowsOnlyTheOriginalConversation() async throws {
        try await withUIAsyncRenderTurn(language: "en") {
            let root = TestScratch.directory.appending(path: "filicon-form-scope-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            let scope = UUID(), other = UUID()
            let params = try JSONDecoder().decode(MCPJSONValue.self, from: Data(#"{"message":"Confirm","requestedSchema":{"type":"object","properties":{}}}"#.utf8))
            let form = try MCPElicitationForm(params: params)
            func presentation(_ name: String, _ conversation: UUID) -> MCPFormPresentation {
                .init(id: UUID(), target: .init(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: conversation.uuidString,
                    toolName: "send", arguments: .object([:]), generation: 0), serverName: name, accountName: "Work",
                      argumentsSummary: "{}", form: form, expiresAt: Date().addingTimeInterval(300))
            }
            let own = presentation("AlphaServer", scope), foreign = presentation("BetaServer", other)
            for (value, expected) in [(own, true), (foreign, false)] {
                model.pendingMCPForms = [value]
                let content = MCPApprovalPanel(conversationID: scope).environmentObject(model)
                    .environment(\.locale, Locale(identifier: "en")).environment(\.colorScheme, .light)
                    .frame(width: 420, height: 440, alignment: .top).background(Color.white)
                let host = NSHostingView(rootView: content)
                host.appearance = NSAppearance(named: .aqua)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 440),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let image = try #require(bitmap.cgImage)
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate; request.recognitionLanguages = ["en-US"]
                try VNImageRequestHandler(cgImage: image).perform([request])
                let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined().lowercased()
                if expected { #expect(text.contains("alphaserver"), "Expected own server in panel: \(text)") }
                else { #expect(!text.contains("betaserver"), "Foreign server must not appear: \(text)") }
                window.contentView = nil
            }
        }
    }

    @Test(.serialized, arguments: ["en", "zh-Hant"])
    @MainActor func nativeApprovalCanScrollToTheEndOfLongArguments(language: String) async throws {
        try await withUIAsyncRenderTurn(language: language) {
            let root = TestScratch.directory.appending(path: "filicon-mcp-approval-args-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            let scope = UUID(), authorization = MCPAuthorizationCoordinator()
            let target = await authorization.makeTarget(serverIdentifier: "fixture", accountIdentifier: "fixture",
                conversationIdentifier: scope.uuidString, toolName: "send", arguments: .object([:]), configurationVersion: 1)
            let tool = MCPToolDescriptor(serverIdentifier: "fixture", name: "send", description: nil, inputSchema: .object([:]))
            guard case .approvalRequired(let request) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
                Issue.record("Expected approval"); return
            }
            let body = "HEADMARKER " + String(repeating: "readable text ", count: 700) + "TAILMARKER"
            let summary = try MCPArgumentsSummary.fullReview(.object(["body": .string(body)]))
            model.pendingMCPApprovals = [.init(request: request, serverName: "Fixture", accountName: "Account",
                                               argumentsSummary: summary, policy: .init())]
            let content = MCPApprovalPanel(conversationID: scope).environmentObject(model)
                .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light)
                .frame(width: 500, height: 480, alignment: .top).background(Color.white)
            let host = NSHostingView(rootView: content)
            host.appearance = NSAppearance(named: .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            func scrollViews(_ view: NSView) -> [NSScrollView] {
                let current = (view as? NSScrollView).map { [$0] } ?? []
                return current + view.subviews.flatMap(scrollViews)
            }
            let scroll = try #require(scrollViews(host).first { view in
                guard let document = view.documentView else { return false }
                return document.bounds.height > view.contentSize.height + 10
            })
            let document = try #require(scroll.documentView)
            let offset = document.isFlipped ? max(0, document.bounds.height - scroll.contentSize.height) : 0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: offset)); scroll.reflectScrolledClipView(scroll.contentView)
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let directory = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "mcp-approval-arguments-bottom-\(language).png"))
            }
            let image = try #require(bitmap.cgImage), recognition = VNRecognizeTextRequest()
            recognition.recognitionLevel = .accurate; recognition.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: image).perform([recognition])
            let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            #expect(text.contains("tailmarker"), "The final argument text must be reachable: \(text)")
            if language == "en" { #expect(text.contains("allow once"), "Approval controls must remain visible: \(text)") }
        }
    }
}
