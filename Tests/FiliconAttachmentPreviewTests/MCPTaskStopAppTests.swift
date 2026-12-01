import Foundation
import Testing
import FiliconDomain
import FiliconProviderKit
import FiliconAppServices
import FiliconMCP
@testable import Filicon

actor StopFixtureProbe {
    private(set) var started = false
    private(set) var methods: [String] = []
    func record(_ method: String, plain: Bool = false) {
        methods.append(method)
        if method == "tasks/get" || (plain && method == "tools/call") { started = true }
    }
}

actor StopFixtureTransport: MCPGuardedTransport, MCPInteractiveTransport, MCPTransportRetirementObserving {
    let probe: StopFixtureProbe
    let supportsTasks: Bool
    let legacy: Bool
    let transportFailure: Bool
    let pollFailure: Bool
    let invalidPoll: Bool
    let unexpectedTask: Bool
    let invalidHandle: Bool
    let retirement = MCPReplyFence()
    init(probe: StopFixtureProbe, supportsTasks: Bool = true, legacy: Bool = false, transportFailure: Bool = false, pollFailure: Bool = false, invalidPoll: Bool = false, unexpectedTask: Bool = false, invalidHandle: Bool = false) {
        self.probe = probe; self.supportsTasks = supportsTasks; self.legacy = legacy; self.transportFailure = transportFailure; self.pollFailure = pollFailure; self.invalidPoll = invalidPoll; self.unexpectedTask = unexpectedTask; self.invalidHandle = invalidHandle
    }
    func retirementFence() async -> MCPReplyFence? { retirement }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async { retirement.invalidate() }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration,
                 serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: serverRequestHandler)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit {}
        await probe.record(request.method, plain: !supportsTasks || invalidHandle)
        switch request.method {
        case "initialize":
            if legacy { return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)])) }
            return .init(id: request.id, error: .init(code: -32601, message: "modern only"))
        case "server/discover":
            return .init(id: request.id, result: .object([
                "supportedVersions": .array([.string(MCPProtocol.current)]),
                "capabilities": .object(["tools": .object([:]), "extensions": .object(supportsTasks ? ["io.modelcontextprotocol/tasks": .object([:])] : [:])])]))
        case "tools/list":
            return .init(id: request.id, result: .object(["tools": .array([.object([
                "name": .string("remote"), "inputSchema": .object(["type": .string("object")]),
                "annotations": .object(["readOnlyHint": .bool(true), "destructiveHint": .bool(false), "openWorldHint": .bool(false)])])])]))
        case "tools/call", "tasks/get":
            if transportFailure { throw URLError(.networkConnectionLost) }
            if pollFailure && request.method == "tasks/get" { throw URLError(.networkConnectionLost) }
            if invalidHandle && request.method == "tools/call" { return .init(id: request.id, result: .object(["resultType": .string("task"), "taskId": .string("different-secret")])) }
            if !supportsTasks && !unexpectedTask { try await Task.sleep(for: .seconds(60)) }
            return .init(id: request.id, result: .object([
                "taskId": .string(invalidPoll && request.method == "tasks/get" ? "different-secret" : "synthetic-task"), "status": .string("working"),
                "createdAt": .string("2026-11-18T00:00:00Z"), "lastUpdatedAt": .string("2026-11-18T00:00:00Z"),
                "ttlMs": .number(30_000), "pollIntervalMs": .number(request.method == "tools/call" ? 0 : 60_000),
                "resultType": .string(request.method == "tools/call" ? "task" : "complete")]))
        case "tasks/cancel": return .init(id: request.id, result: .object(["resultType": .string("complete")]))
        default: throw MCPError.unavailable("Unexpected synthetic request")
        }
    }
}

struct StopFixtureFactory: MCPConnectionFactory {
    let probe: StopFixtureProbe
    var supportsTasks = true
    var legacy = false
    var transportFailure = false
    var pollFailure = false
    var invalidPoll = false
    var unexpectedTask = false
    var invalidHandle = false
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: StopFixtureTransport(probe: probe, supportsTasks: supportsTasks, legacy: legacy, transportFailure: transportFailure, pollFailure: pollFailure, invalidPoll: invalidPoll, unexpectedTask: unexpectedTask, invalidHandle: invalidHandle), supportsElicitationForm: true)
    }
}

struct StopFixtureProvider: AIProvider {
    let descriptor: ProviderDescriptor
    let modelID: ModelID
    func models() async throws -> [AIModel] { [.init(id: modelID)] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { continuation in
            do {
                let call = try NormalizedToolCall(id: "remote-task", name: "mcp__fixture__remote", argumentsJSON: Data("{}".utf8))
                continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                continuation.yield(.toolCallArgumentsDelta(id: call.id, delta: "{}"))
                continuation.yield(.toolCallCompleted(call))
                continuation.yield(.completed(.toolUse))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
}

private struct UnsavedOutcomeProvider: AIProvider {
    let descriptor: ProviderDescriptor
    let modelID: ModelID
    let unsaved: Bool
    func models() async throws -> [AIModel] { [.init(id: modelID)] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: ToolRemoteOutcomeUnknown(finalStateUnsaved: unsaved)) }
    }
}

@MainActor
private func waitForStopFixture(_ stage: String, _ condition: () async -> Bool) async throws {
    for _ in 0..<1_000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw MCPError.unavailable("Synthetic fixture timed out at \(stage)")
}

@Test(.timeLimit(.minutes(1)), arguments: ["stop", "plain-stop", "legacy-stop", "plain-disconnect", "task-disconnect", "task-invalid", "unexpected-task", "invalid-handle", "delete", "account"]) @MainActor
func stoppingAnMCPTaskShowsUnknownRemoteOutcomeInTheApp(mode: String) async throws {
    let root = TestScratch.directory.appending(path: "filicon-mcp-stop-\(UUID().uuidString)")
    let probe = StopFixtureProbe()
    let credentials = KeychainCredentialStore(service: "com.filicon.synthetic-stop.\(UUID().uuidString)")
    let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                         credentialStoreOverride: credentials, mcpConnectionFactoryOverride: StopFixtureFactory(probe: probe,
                            supportsTasks: !["plain-stop", "legacy-stop", "plain-disconnect", "unexpected-task"].contains(mode), legacy: mode == "legacy-stop",
                            transportFailure: mode == "plain-disconnect", pollFailure: mode == "task-disconnect", invalidPoll: mode == "task-invalid", unexpectedTask: mode == "unexpected-task", invalidHandle: mode == "invalid-handle"))
    defer { try? FileManager.default.removeItem(at: root) }
    await model.bootstrap()
    await model.setAutomationRuntimeActive(false)
    await model.addMCPHTTPServer(identifier: "fixture", displayName: "Synthetic", endpoint: "https://fixture.example/mcp")
    await model.refreshMCP()
    do {
        try await waitForStopFixture("catalog") { model.mcpCatalog.tools.contains { $0.name == "remote" } }
    } catch {
        Issue.record("Synthetic discovery methods: \(await probe.methods); statuses: \(model.mcpCatalog.statuses); error: \(model.errorMessage ?? "none")")
        throw error
    }
    let conversation = try #require(model.selectedConversation)
    await model.registry.register(StopFixtureProvider(descriptor: .init(id: conversation.providerID, displayName: "Offline fixture", requiresAPIKey: false), modelID: conversation.modelID))
    model.availableModels = [.init(id: conversation.modelID)]
    model.draft = "Run the synthetic remote task."
    model.send()
    try await waitForStopFixture("approval") { !model.pendingAutoReviewApprovals.isEmpty || !model.running.contains(conversation.id) }
    let approval = try #require(model.pendingAutoReviewApprovals.first)
    model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
    try await waitForStopFixture("tool start") {
        if let request = model.pendingMCPApprovals.first {
            model.resolveMCPApproval(request, resolution: .allowOnce)
        }
        return await probe.started || !model.running.contains(conversation.id)
    }
    #expect(await probe.started)
    if mode != "plain-disconnect" && mode != "task-disconnect" && mode != "task-invalid" && mode != "unexpected-task" && mode != "invalid-handle" { model.cancel() }
    if mode == "delete" { model.deleteConversation(id: conversation.id) }
    if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "synthetic-next-account") }
    try await waitForStopFixture("stop") { !model.running.contains(conversation.id) }
    let notice = FiliconLocalization.message(ToolRemoteOutcomeUnknown().localizedDescription)
    if mode != "stop" && mode != "plain-stop" && mode != "legacy-stop" && mode != "plain-disconnect" && mode != "task-disconnect" && mode != "task-invalid" && mode != "unexpected-task" && mode != "invalid-handle" {
        #expect(model.errorMessage?.contains(notice) != true)
    } else {
        let message = try #require(model.errorMessage)
        #expect(message.contains(notice))
        #expect(!message.contains("different-secret"))
        #expect(message.contains(FiliconLocalization.message("The final conversation state was not saved.")) == !["plain-disconnect", "task-disconnect", "task-invalid", "unexpected-task", "invalid-handle"].contains(mode))
    }
    let methods = await probe.methods
    #expect(methods.filter { $0 == "tools/call" }.count == 1)
    #expect(methods.contains("tasks/get") == !["plain-stop", "legacy-stop", "plain-disconnect", "unexpected-task", "invalid-handle"].contains(mode))
    #expect(methods.filter { $0 == "tasks/cancel" }.count <= 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true]) @MainActor
func directChatPreservesRemoteOutcomeUnsavedState(unsaved: Bool) async throws {
    let root = TestScratch.directory.appending(path: "filicon-direct-unsaved-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let credentials = KeychainCredentialStore(service: "com.filicon.synthetic-direct-unsaved.\(UUID().uuidString)")
    let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
    await model.bootstrap()
    await model.setAutomationRuntimeActive(false)
    model.setWorkflowRuntimeActive(false)
    let conversation = try #require(model.selectedConversation)
    await model.registry.register(UnsavedOutcomeProvider(
        descriptor: .init(id: conversation.providerID, displayName: "Synthetic", requiresAPIKey: false),
        modelID: conversation.modelID, unsaved: unsaved))
    model.availableModels = [.init(id: conversation.modelID)]
    model.draft = "Run the synthetic remote action"
    model.send()
    try await waitForStopFixture("direct outcome") { !model.running.contains(conversation.id) }
    let message = try #require(model.errorMessage)
    #expect(message.contains(FiliconLocalization.message(ToolRemoteOutcomeUnknown().localizedDescription)))
    #expect(message.contains(FiliconLocalization.message("The final conversation state was not saved.")) == unsaved)
}
