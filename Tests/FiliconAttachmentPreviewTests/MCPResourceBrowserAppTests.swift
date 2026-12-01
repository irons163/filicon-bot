import AppKit
import SwiftUI
import Testing
import Vision
import FiliconMCP
import FiliconVoice
import FiliconDomain
import FiliconAppServices
import FiliconPersistence
import FiliconProviderKit
import CSQLite
@testable import Filicon

private actor ResourceBrowserGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor ResourceComposerProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct ResourceComposerProvider: AIProvider {
    let descriptor: ProviderDescriptor
    let modelID: ModelID
    let probe: ResourceComposerProbe
    func models() async throws -> [AIModel] {
        [.init(id: modelID, capabilities: .init(inputModalities: [.text, .image]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor ResourceMutableModelCatalog {
    private var values: [AIModel]
    init(_ values: [AIModel]) { self.values = values }
    func replace(_ values: [AIModel]) { self.values = values }
    func models() -> [AIModel] { values }
}

private struct ResourceMutableCatalogProvider: AIProvider {
    let descriptor: ProviderDescriptor
    let catalog: ResourceMutableModelCatalog
    let probe: ResourceComposerProbe
    func models() async throws -> [AIModel] { await catalog.models() }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        ResourceComposerProvider(descriptor: descriptor, modelID: request.modelID, probe: probe).stream(request)
    }
}

private final class ResourceAttachmentQuotaGate: @unchecked Sendable {
    private let condition = NSCondition()
    private let point: StorageQuotaFaultPoint
    private var armed = false, waiting = false, released = false
    init(point: StorageQuotaFaultPoint = .afterReservationPersist) { self.point = point }
    func arm() { condition.lock(); armed = true; condition.unlock() }
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return waiting }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func inject(_ point: StorageQuotaFaultPoint) {
        guard point == self.point else { return }
        condition.lock(); defer { condition.unlock() }
        guard armed else { return }
        armed = false; waiting = true; condition.broadcast()
        while !released { condition.wait() }
    }
}

private final class PromptReferenceFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func set(_ value: Bool) { lock.lock(); armed = value; lock.unlock() }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        lock.lock(); let shouldFail = armed && point == .beforeCommitDatabase; lock.unlock()
        if shouldFail { throw CocoaError(.fileWriteUnknown) }
    }
}

private actor ResourceBrowserConnection: MCPGuardedResourceConnection, MCPInteractiveResourceConnection, MCPGuardedPromptConnection, MCPGuardedCompletionConnection, MCPGuardedResourceTemplateConnection, MCPConnectionRetirementObserving, MCPConnectionContentChangeObserving, MCPConnectionResourceUpdateWatching {
    nonisolated let retirement = MCPReplyFence()
    nonisolated let changes = MCPContentChangeFeed()
    let gate: ResourceBrowserGate?
    let empty: Bool
    let completionSupported: Bool
    let binary: Data?
    let promptOverride: MCPPromptResult?
    let updateOnWatch: Bool
    let resourceResults: [MCPResourceResult]?
    let unwatchableURIs: Set<String>
    let watchErrors: [String: MCPError]
    let watchGate: ResourceBrowserGate?
    let watchGateURI: String?
    private(set) var watchURIs: [String] = []
    private(set) var listStarts = 0
    private(set) var readStarts: [String] = []
    private(set) var replies: [String] = []
    private(set) var promptStarts: [[String: String]] = []
    private(set) var promptListStarts = 0
    private(set) var promptReplies = 0
    private(set) var completionCalls: [MCPJSONValue] = []
    private(set) var completionReferences: [MCPCompletionReference] = []
    private(set) var templateListStarts = 0
    init(gate: ResourceBrowserGate? = nil, empty: Bool = false, completionSupported: Bool = true,
         binary: Data? = nil, promptOverride: MCPPromptResult? = nil, updateOnWatch: Bool = false,
         resourceResults: [MCPResourceResult]? = nil, unwatchableURIs: Set<String> = [], watchErrors: [String: MCPError] = [:],
         watchGate: ResourceBrowserGate? = nil, watchGateURI: String? = nil) {
        self.gate = gate; self.empty = empty; self.completionSupported = completionSupported
        self.binary = binary; self.promptOverride = promptOverride; self.updateOnWatch = updateOnWatch
        self.resourceResults = resourceResults
        self.unwatchableURIs = unwatchableURIs; self.watchErrors = watchErrors
        self.watchGate = watchGate; self.watchGateURI = watchGateURI
    }
    func supportsArgumentCompletion() async -> Bool { completionSupported }
    func retirementFence() async -> MCPReplyFence? { retirement }
    func contentListFence(_ kind: MCPContentListKind) async -> MCPReplyFence { changes.fence(for: kind) }
    func watchResource(uri: String, authority: MCPReplyAuthority) async throws -> MCPResourceUpdateLease? {
        try authority.commit { watchURIs.append(uri) }
        if let failure = watchErrors[uri] { throw failure }
        if unwatchableURIs.contains(uri) { return nil }
        let watch = try changes.watchResource(uri: uri)
        if updateOnWatch { try changes.resourceUpdated(uri: uri) }
        if let watchGate, watchGateURI == uri { await watchGate.wait() }
        try authority.commit {}
        return MCPResourceUpdateLease(watch: watch, release: {})
    }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] { [] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { .init(content: []) }
    func listResources() async throws -> [MCPResourceDescriptor] { throw MCPError.unavailable("Guarded path expected") }
    func listResources(authority: MCPReplyAuthority) async throws -> [MCPResourceDescriptor] {
        if let gate { await gate.wait() }
        try authority.commit { listStarts += 1 }
        return [.init(uri: "fixture://alpha", name: "Alpha", description: "Synthetic document", mimeType: "text/plain"),
                .init(uri: "fixture://beta", name: "Beta", description: nil, mimeType: "text/plain")]
    }
    func readResource(uri: String) async throws -> MCPResourceResult { throw MCPError.unavailable("Interactive path expected") }
    func readResource(uri: String, authority: MCPReplyAuthority,
                      serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPResourceResult {
        let readIndex = try authority.commit { readStarts.append(uri); return readStarts.count - 1 }
        let request = try JSONDecoder().decode(MCPServerRequest.self, from: Data(#"{"jsonrpc":"2.0","id":"form","method":"elicitation/create","params":{"message":"Confirm read","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"]}}}"#.utf8))
        let reply = try await serverRequestHandler(request)
        try authority.combining(reply.authority).commit { replies.append(uri) }
        if let resourceResults, !resourceResults.isEmpty { return resourceResults[min(readIndex, resourceResults.count - 1)] }
        if let binary { return .init(contents: [.init(type: "blob", data: binary.base64EncodedString(), mimeType: "image/png", uri: uri)]) }
        return .init(contents: empty ? [] : [.init(type: "text", text: "Synthetic result for \(uri)", mimeType: "text/plain", uri: uri)])
    }
    func listResourceTemplates(authority: MCPReplyAuthority) async throws -> [MCPResourceTemplateDescriptor] {
        if let gate { await gate.wait() }
        try authority.commit { templateListStarts += 1 }
        return [.init(uriTemplate: "fixture://docs/{name}{?format,tags*}", name: "Document template", description: "Synthetic template"),
                .init(uriTemplate: "fixture://docs/{bad", name: "Invalid template")]
    }
    func listPrompts(authority: MCPReplyAuthority) async throws -> [MCPPromptDescriptor] {
        try authority.commit { promptListStarts += 1 }
        return [.init(name: "review", title: "Review code", description: "Review a snippet",
                      arguments: [.init(name: "code", description: "Source code", required: true), .init(name: "language")])]
    }
    func getPrompt(name: String, arguments: [String: String], authority: MCPReplyAuthority,
                   serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPPromptResult {
        try authority.commit { promptStarts.append(arguments) }
        let request = try JSONDecoder().decode(MCPServerRequest.self, from: Data(#"{"jsonrpc":"2.0","id":"prompt-form","method":"elicitation/create","params":{"message":"Confirm prompt","requestedSchema":{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"]}}}"#.utf8))
        let reply = try await serverRequestHandler(request)
        try authority.combining(reply.authority).commit { promptReplies += 1 }
        if let promptOverride { return promptOverride }
        return .init(description: "Review", messages: [
            .init(role: "user", content: .object([
                "type": .string("text"), "text": .string("Review: \(arguments["code"] ?? "")")])),
            .init(role: "assistant", content: .object([
                "type": .string("image"), "mimeType": .string("image/png"), "data": .string("AQID")]))
        ])
    }
    func completeArgument(reference: MCPCompletionReference, name: String, value: String, context: [String: String],
                          authority: MCPReplyAuthority) async throws -> MCPCompletionResult {
        if let gate { await gate.wait() }
        guard reference == .prompt("review") || reference == .resource("fixture://docs/{name}{?format,tags*}") else {
            throw MCPError.malformedMessage("Unexpected completion reference")
        }
        try authority.commit {
            completionReferences.append(reference)
            completionCalls.append(.object(["name": .string(name), "value": .string(value),
                                           "context": .object(context.mapValues { .string($0) })]))
        }
        return .init(values: ["Swift", "SwiftUI"], total: 3, hasMore: true)
    }
    func close() async {}
}

private struct ResourceBrowserFactory: MCPConnectionFactory {
    let connection: ResourceBrowserConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private struct ResourceBrowserClientFactory: MCPConnectionFactory {
    let client: MCPClient
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { client }
}

private actor BrowserNoIdleStreamFixture: MCPHTTPStandaloneLifecycleReporting {
    let endpoint = URL(string: "https://fixture.example/mcp")!
    private(set) var subscriptions = 0
    private(set) var streamStarted = false
    private var allowsStream: Bool
    private let streamGate: ResourceBrowserGate?
    private var disconnected: (@Sendable () -> Void)?
    private var streamWaiter: CheckedContinuation<MCPHTTPResponse, any Error>?
    init(allowsStream: Bool = false, streamGate: ResourceBrowserGate? = nil) {
        self.allowsStream = allowsStream; self.streamGate = streamGate
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse { try handle(request, authority: .init()) }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try handle(request, authority: .init())
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try handle(request, authority: authority)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit {}; return response(status: 202, body: "")
    }
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try handle(request, authority: authority ?? .init())
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent, onRetry: onRetry,
            onConnected: {}, onDisconnected: {}, onSessionExpired: onSessionExpired)
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void, onRetry: @escaping @Sendable (UInt64) -> Void,
        onConnected: @escaping @Sendable () -> Void, onDisconnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try authority.commit {}
        guard allowsStream else { throw MCPError.http(status: 405) }
        if let streamGate { await streamGate.wait() }
        try Task.checkCancellation(); try authority.commit {}
        onConnected(); disconnected = onDisconnected; streamStarted = true
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { streamWaiter = $0 }
        } onCancel: { Task { await self.drop() } }
    }
    func drop() {
        allowsStream = false
        disconnected?(); disconnected = nil
        streamWaiter?.resume(throwing: URLError(.networkConnectionLost)); streamWaiter = nil
    }
    private func handle(_ request: URLRequest, authority: MCPReplyAuthority) throws -> MCPHTTPResponse {
        let rpc = try JSONDecoder().decode(MCPJSONValue.self, from: request.httpBody ?? Data()).objectValue ?? [:]
        guard let method = rpc["method"]?.stringValue else { throw MCPError.malformedMessage("fixture method") }
        let id = rpc["id"] ?? .number(0)
        try authority.commit { if method == "resources/subscribe" { subscriptions += 1 } }
        if method == "notifications/initialized" { return response(status: 202, body: "") }
        let result: MCPJSONValue
        switch method {
        case "initialize": result = .object(["protocolVersion": .string(MCPProtocol.legacy),
            "capabilities": .object(["resources": .object(["subscribe": .bool(true), "listChanged": .bool(true)])])])
        case "resources/list": result = .object(["resources": .array([.object(["uri": .string("fixture://one"), "name": .string("Alpha")])])])
        case "resources/read": result = .object(["contents": .array([.object(["uri": .string("fixture://one"), "text": .string("snapshot")])])])
        case "resources/subscribe", "resources/unsubscribe": result = .object([:])
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
        let body = try JSONEncoder().encode(MCPJSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
        return response(status: 200, data: body)
    }
    private func response(status: Int, body: String) -> MCPHTTPResponse { response(status: status, data: Data(body.utf8)) }
    private func response(status: Int, data: Data) -> MCPHTTPResponse {
        .init(data: data, response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil,
            headerFields: status == 200 ? ["Content-Type": "application/json", "MCP-Session-Id": "fixture-session"] : [:])!)
    }
}

@MainActor private struct ResourceBrowserHarness {
    let root: URL
    let model: AppModel
    let session: MCPResourceBrowserSession
    let connection: ResourceBrowserConnection
    static func make(gate: ResourceBrowserGate? = nil, empty: Bool = false, completionSupported: Bool = true,
                     composer: Bool = false, binary: Data? = nil, quotaGate: ResourceAttachmentQuotaGate? = nil,
                     promptOverride: MCPPromptResult? = nil, referenceFault: PromptReferenceFault? = nil,
                     updateOnWatch: Bool = false, resourceResults: [MCPResourceResult]? = nil,
                     unwatchableURIs: Set<String> = [], watchErrors: [String: MCPError] = [:], watchGate: ResourceBrowserGate? = nil,
                     watchGateURI: String? = nil) async throws -> Self {
        let root = TestScratch.directory.appending(path: "filicon-resource-browser-\(UUID().uuidString)")
        let connection = ResourceBrowserConnection(gate: gate, empty: empty, completionSupported: completionSupported,
                                                   binary: binary, promptOverride: promptOverride, updateOnWatch: updateOnWatch,
                                                   resourceResults: resourceResults, unwatchableURIs: unwatchableURIs, watchErrors: watchErrors,
                                                   watchGate: watchGate, watchGateURI: watchGateURI)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             quotaFaultInjector: { quotaGate?.inject($0) },
                             attachmentFaultInjector: { try referenceFault?.inject($0) },
                             mcpConnectionFactoryOverride: ResourceBrowserFactory(connection: connection))
        if composer { await model.bootstrap(); await model.setAutomationRuntimeActive(false) }
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: "https://fixture.example/mcp")
        let definition = try #require(model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        let session = try #require(model.makeMCPResourceBrowser(definition: definition, slot: slot,
                                                                conversationID: composer ? model.selection : nil))
        return .init(root: root, model: model, session: session, connection: connection)
    }
    func cleanup() { model.releaseMCPResourceBrowser(session); try? FileManager.default.removeItem(at: root) }
}

@MainActor private func waitForBrowser(file: String = #fileID, line: Int = #line, _ predicate: () async -> Bool) async throws {
    for _ in 0..<500 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
    throw MCPError.unavailable("Timed out waiting at \(file):\(line)")
}

@MainActor private func fetchReviewedPrompt(_ f: ResourceBrowserHarness) async throws {
    f.session.changeSection(.prompts)
    try await waitForBrowser { f.session.promptsLoaded }
    f.session.selectPrompt(try #require(f.session.prompts.first))
    f.session.setPromptArgument("example", for: "code")
    f.session.getSelectedPrompt()
    try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
    f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
    try await waitForBrowser { !f.session.loading }
}

@MainActor private func completeResourceRead(_ f: ResourceBrowserHarness) async throws {
    var answered = Set<UUID>()
    for _ in 0..<500 {
        for form in f.model.pendingMCPForms where answered.insert(form.id).inserted {
            f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        }
        if !f.session.loading { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw MCPError.unavailable("Timed out completing resource reads")
}

@Suite("MCP resource browser")
struct MCPResourceBrowserAppTests {
    @Test @MainActor func delayedIdleStreamRefreshesListAndEnablesMonitoring() async throws {
        let root = TestScratch.directory.appending(path: "filicon-delayed-idle-stream-\(UUID().uuidString)")
        let gate = ResourceBrowserGate(), fixture = BrowserNoIdleStreamFixture(allowsStream: true, streamGate: gate)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpConnectionFactoryOverride: ResourceBrowserClientFactory(client: client))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: fixture.endpoint.absoluteString)
        let definition = try #require(model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        let session = try #require(model.makeMCPResourceBrowser(definition: definition, slot: slot, conversationID: model.selection))
        defer { model.releaseMCPResourceBrowser(session); Task { await gate.release(); await client.close(); await fixture.drop() }; try? FileManager.default.removeItem(at: root) }
        session.refresh(); try await waitForBrowser { session.hasLoaded && session.listMonitoringUnavailable }
        session.read(try #require(session.resources.first)); try await waitForBrowser { session.hasRead }
        #expect(session.resourceMonitoringIncomplete)
        #expect(await fixture.subscriptions == 0)
        await gate.release()
        try await waitForBrowser { session.hasLoaded && !session.listMonitoringUnavailable && session.selected == nil }
        session.read(try #require(session.resources.first)); try await waitForBrowser { session.hasRead }
        #expect(!session.resourceMonitoringIncomplete)
        #expect(await fixture.subscriptions == 1)
    }
    @Test @MainActor func idleStreamLossImmediatelyBlocksOldResourceInsertion() async throws {
        let root = TestScratch.directory.appending(path: "filicon-idle-stream-loss-\(UUID().uuidString)")
        let fixture = BrowserNoIdleStreamFixture(allowsStream: true)
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpConnectionFactoryOverride: ResourceBrowserClientFactory(client: client))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: fixture.endpoint.absoluteString)
        try await client.connect()
        try await waitForBrowser { await fixture.streamStarted }
        let definition = try #require(model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        let session = try #require(model.makeMCPResourceBrowser(definition: definition, slot: slot, conversationID: model.selection))
        defer { model.releaseMCPResourceBrowser(session); Task { await client.close(); await fixture.drop() }; try? FileManager.default.removeItem(at: root) }
        session.refresh(); try await waitForBrowser { session.hasLoaded }
        #expect(!session.listMonitoringUnavailable)
        session.read(try #require(session.resources.first)); try await waitForBrowser { session.hasRead }
        #expect(!session.resourceMonitoringIncomplete)
        await fixture.drop()
        #expect(!model.insertMCPResourceJSON(session, index: 0))
        try await waitForBrowser { session.listMonitoringUnavailable }
        #expect(model.draft.isEmpty && !session.hasRead)
    }
    @Test(arguments: ["en", "zh-Hant"]) @MainActor func rejectedIdleStreamShowsMonitoringWarningsAndStillAllowsReads(language: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-no-idle-stream-\(UUID().uuidString)")
        let fixture = BrowserNoIdleStreamFixture()
        let transport = try MCPHTTPTransport(endpoint: fixture.endpoint, legacy: true, loader: fixture)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpConnectionFactoryOverride: ResourceBrowserClientFactory(client: client))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: fixture.endpoint.absoluteString)
        let definition = try #require(model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        let session = try #require(model.makeMCPResourceBrowser(definition: definition, slot: slot, conversationID: model.selection))
        defer { model.releaseMCPResourceBrowser(session); Task { await client.close() }; try? FileManager.default.removeItem(at: root) }
        session.refresh(); try await waitForBrowser { session.hasLoaded }
        #expect(session.listMonitoringUnavailable)
        session.read(try #require(session.resources.first)); try await waitForBrowser { session.hasRead }
        #expect(session.resourceMonitoringIncomplete)
        #expect(await fixture.subscriptions == 0)
        #expect(model.insertMCPResourceJSON(session, index: 0))
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: session).environmentObject(model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 620, height: 520)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Live list updates are unavailable"))
                #expect(text.contains("Some resource changes cannot be monitored"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "no-idle-stream-\(language).png"))
            }
        }
    }
    @Test(arguments: ["legacy", "modern"]) @MainActor func childMonitoringUsesActualStdioConnection(mode: String) async throws {
        let script = """
        import json,sys
        mode=sys.argv[1]; subscriptions={}; reads=0; lists=0
        def send(v): print(json.dumps(v),flush=True)
        def result(i,v): send({'jsonrpc':'2.0','id':i,'result':v})
        def event(i,method,extra):
          p={'_meta':{'io.modelcontextprotocol/subscriptionId':i}}; p.update(extra)
          send({'jsonrpc':'2.0','method':method,'params':p})
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id'); p=r.get('params',{})
          if m=='server/discover':
            if mode=='legacy': send({'jsonrpc':'2.0','id':i,'error':{'code':-32601,'message':'legacy'}})
            else: result(i,{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}})
          elif m=='initialize': result(i,{'protocolVersion':'2025-11-25','capabilities':{'resources':{'subscribe':True}},'serverInfo':{'name':'fixture','version':'1'}})
          elif m=='resources/subscribe': subscriptions[p['uri']]=None; result(i,{})
          elif m=='resources/unsubscribe': subscriptions.pop(p['uri'],None); result(i,{})
          elif m=='subscriptions/listen':
            flags=p['notifications']; uri=flags['resourceSubscriptions'][0]; subscriptions[uri]=i
            event(i,'notifications/subscriptions/acknowledged',{'notifications':flags})
          elif m=='notifications/cancelled':
            old=p['requestId']; subscriptions={k:v for k,v in subscriptions.items() if v!=old}
          elif m=='resources/list':
            lists+=1
            if lists>1 and 'fixture://child' in subscriptions:
              if mode=='legacy': send({'jsonrpc':'2.0','method':'notifications/resources/updated','params':{'uri':'fixture://child'}})
              else: event(subscriptions['fixture://child'],'notifications/resources/updated',{'uri':'fixture://child'})
            result(i,{'resultType':'complete','resources':[{'uri':'fixture://root','name':'Root'}]})
          elif m=='resources/read':
            reads+=1
            result(i,{'resultType':'complete','contents':[{'uri':'fixture://child','text':'old' if reads==1 else 'fresh'}]})
        """
        let root = TestScratch.directory.appending(path: "filicon-child-stdio-\(UUID().uuidString)")
        let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, mode]))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             mcpConnectionFactoryOverride: ResourceBrowserClientFactory(client: client))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        await model.addMCPHTTPServer(identifier: "fixture", displayName: "Fixture", endpoint: "https://fixture.example/mcp")
        let definition = try #require(model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        let session = try #require(model.makeMCPResourceBrowser(definition: definition, slot: slot, conversationID: model.selection))
        defer { model.releaseMCPResourceBrowser(session); Task { await client.close() }; try? FileManager.default.removeItem(at: root) }
        session.refresh(); try await waitForBrowser { session.hasLoaded }
        session.read(try #require(session.resources.first))
        try await waitForBrowser { session.hasRead }
        #expect(session.contents.first?.text == "fresh")
        #expect(!session.resourceMonitoringIncomplete)
        _ = try await client.listResources()
        #expect(!model.insertMCPResourceJSON(session, index: 0))
        try await waitForBrowser { session.resourceChanged }
        #expect(model.draft.isEmpty && session.contents.isEmpty)
    }
    @Test(arguments: ["not-found", "unauthorized"]) @MainActor func childWatchErrorsDoNotHideAuthorizationFailure(kind: String) async throws {
        let result = MCPResourceResult(contents: [.init(type: "text", text: "snapshot", uri: "fixture://child")])
        let failure: MCPError = kind == "not-found" ? .rpc(code: -32002, message: "not found") : .http(status: 401)
        let f = try await ResourceBrowserHarness.make(resourceResults: [result], watchErrors: ["fixture://child": failure])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        if kind == "not-found" {
            #expect(f.session.hasRead && f.session.resourceMonitoringIncomplete && f.session.error == nil)
        } else {
            #expect(!f.session.hasRead && f.session.contents.isEmpty)
            #expect(f.session.error?.contains("401") == true)
        }
    }
    @Test @MainActor func changingURISetStopsAtBoundAndReportsIncompleteMonitoring() async throws {
        let results = (0..<9).map { MCPResourceResult(contents: [.init(type: "text", text: "item \($0)", uri: "fixture://child/\($0)")]) }
        let f = try await ResourceBrowserHarness.make(resourceResults: results)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.contents.first?.text == "item 7")
        #expect(f.session.resourceMonitoringIncomplete)
        #expect(await f.connection.readStarts.count == 8)
        #expect(await f.connection.watchURIs.count == 8)
    }

    @Test @MainActor func duplicateReturnedURIsShareOneWatch() async throws {
        let result = MCPResourceResult(contents: [
            .init(type: "text", text: "one", uri: "fixture://child"),
            .init(type: "text", text: "two", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(resourceResults: [result])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.contents.count == 2)
        #expect(!f.session.resourceMonitoringIncomplete)
        #expect(await f.connection.watchURIs.filter { $0 == "fixture://child" }.count == 1)
        #expect(await f.connection.readStarts.count == 2)
    }
    @Test @MainActor func oversizedReturnedURIIsReadableWithMonitoringWarning() async throws {
        let child = "fixture://" + String(repeating: "x", count: 8_192)
        let result = MCPResourceResult(contents: [.init(type: "text", text: "snapshot", uri: child)])
        let f = try await ResourceBrowserHarness.make(resourceResults: [result])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.resourceMonitoringIncomplete)
        #expect(await f.connection.watchURIs.count == 1)
        #expect(await f.connection.readStarts.count == 1)
    }
    @Test @MainActor func changingReturnedURIsAreRecheckedAndObsoleteWatchesReleased() async throws {
        let first = MCPResourceResult(contents: [.init(type: "text", text: "one", uri: "fixture://one")])
        let second = MCPResourceResult(contents: [.init(type: "text", text: "two", uri: "fixture://two")])
        let f = try await ResourceBrowserHarness.make(composer: true, resourceResults: [first, second, second])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.contents.first?.text == "two")
        #expect(await f.connection.readStarts.count == 3)
        #expect(!f.session.resourceMonitoringIncomplete)
        try f.connection.changes.resourceUpdated(uri: "fixture://one")
        #expect(f.session.hasRead)
        try f.connection.changes.resourceUpdated(uri: "fixture://two")
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        try await waitForBrowser { f.session.resourceChanged }
    }

    @Test @MainActor func unwatchableReturnedResourceIsExplicitlyIdentified() async throws {
        let result = MCPResourceResult(contents: [.init(type: "text", text: "snapshot", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(resourceResults: [result], unwatchableURIs: ["fixture://child"])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.contents.first?.text == "snapshot")
        #expect(f.session.resourceMonitoringIncomplete)
        #expect(await f.connection.readStarts.count == 1)
    }

    @Test @MainActor func updateWhileChildSubscriptionStartsPreventsPublishingTheDiscoveryRead() async throws {
        let gate = ResourceBrowserGate()
        let result = MCPResourceResult(contents: [.init(type: "text", text: "old", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(composer: true, resourceResults: [result], watchGate: gate, watchGateURI: "fixture://child")
        defer { Task { await gate.release() }; f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { await gate.entered }
        try f.connection.changes.resourceUpdated(uri: "fixture://child")
        await gate.release()
        try await waitForBrowser { f.session.resourceChanged }
        #expect(!f.session.hasRead && f.session.contents.isEmpty && f.model.draft.isEmpty)
        #expect(await f.connection.readStarts.count == 1)
    }

    @Test @MainActor func largeReturnedSetRemainsReadableWithExplicitMonitoringLimit() async throws {
        let items = (0..<70).map { MCPContent(type: "text", text: "item \($0)", uri: "fixture://child/\($0)") }
        let result = MCPResourceResult(contents: items)
        let f = try await ResourceBrowserHarness.make(resourceResults: [result])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.hasRead && f.session.contents.count == 70)
        #expect(f.session.resourceMonitoringIncomplete)
        #expect(await f.connection.watchURIs.count == 64)
        #expect(await f.connection.readStarts.count == 2)
    }

    @Test @MainActor func childUpdateDuringAttachmentStagingPreventsDraftPublication() async throws {
        let gate = ResourceAttachmentQuotaGate()
        let result = MCPResourceResult(contents: [.init(type: "blob", data: Data([1, 2, 3, 4]).base64EncodedString(), mimeType: "image/png", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate, resourceResults: [result])
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        gate.arm()
        let task = Task { await f.model.attachMCPResource(f.session, index: 0) }
        try await waitForBrowser { gate.entered }
        try f.connection.changes.resourceUpdated(uri: "fixture://child")
        gate.release()
        #expect(!(await task.value))
        #expect(f.model.pendingAttachments.isEmpty && f.model.draft.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        #expect(try await index.draftUploads(owner: owner).isEmpty)
    }
    @Test @MainActor func returnedChildResourceIsWatchedBeforeFinalResult() async throws {
        let old = MCPResourceResult(contents: [.init(type: "text", text: "old", uri: "fixture://child")])
        let fresh = MCPResourceResult(contents: [.init(type: "text", text: "fresh", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(composer: true, resourceResults: [old, fresh])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await completeResourceRead(f)
        #expect(f.session.hasRead)
        #expect(f.session.contents.first?.text == "fresh")
        #expect(await f.connection.readStarts.count == 2)
        #expect(await f.connection.watchURIs.contains("fixture://child"))
        try f.connection.changes.resourceUpdated(uri: "fixture://child")
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        try await waitForBrowser { f.session.resourceChanged }
        #expect(f.session.contents.isEmpty)
    }
    @Test @MainActor func updateBeforeWatchReturnsPreventsResourceRead() async throws {
        let f = try await ResourceBrowserHarness.make(updateOnWatch: true)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { f.session.resourceChanged }
        #expect(await f.connection.readStarts.isEmpty)
        #expect(!f.session.hasRead && f.session.contents.isEmpty)
    }
    @Test @MainActor func resourceUpdateImmediatelyRevokesReviewedResultAndAllowsReread() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        let resource = try #require(f.session.resources.first)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.hasRead }
        try f.connection.changes.resourceUpdated(uri: "fixture://beta")
        #expect(f.session.hasRead)
        try f.connection.changes.resourceUpdated(uri: resource.uri)
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        try await waitForBrowser { f.session.resourceChanged }
        #expect(!f.session.hasRead && f.session.contents.isEmpty && f.session.hasLoaded)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.hasRead }
        #expect(!f.session.resourceChanged)
        #expect(f.model.insertMCPResourceJSON(f.session, index: 0))
    }
    @Test @MainActor func resourceUpdateDuringAttachmentStagingPreventsDraftPublication() async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, binary: Data([1, 2, 3, 4]), quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        let resource = try #require(f.session.resources.first)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.hasRead }
        gate.arm()
        let task = Task { await f.model.attachMCPResource(f.session, index: 0) }
        try await waitForBrowser { gate.entered }
        try f.connection.changes.resourceUpdated(uri: resource.uri)
        gate.release()
        #expect(!(await task.value))
        #expect(f.model.pendingAttachments.isEmpty && f.model.draft.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        #expect(try await index.draftUploads(owner: owner).isEmpty)
    }
    @Test @MainActor func resourceUpdateDuringInteractiveReadCancelsTheOldResult() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        let resource = try #require(f.session.resources.first)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        try f.connection.changes.resourceUpdated(uri: resource.uri)
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.resourceChanged }
        #expect(!f.session.hasRead && f.session.contents.isEmpty)
        #expect(await f.connection.replies.isEmpty)
        #expect(f.model.draft.isEmpty)
    }
    @Test(arguments: ["prompts", "resources"])
    @MainActor func listChangeImmediatelyRevokesOldContentAndRefreshes(kind: String) async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        if kind == "prompts" { try await fetchReviewedPrompt(f) }
        else {
            f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
            f.session.read(try #require(f.session.resources.first))
            try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
            f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
            try await waitForBrowser { f.session.hasRead }
        }
        f.connection.changes.changed(kind == "prompts" ? .prompts : .resources)
        let inserted = kind == "prompts" ? f.model.insertMCPPromptJSON(f.session) : f.model.insertMCPResourceJSON(f.session, index: 0)
        #expect(!inserted)
        #expect(f.model.draft.isEmpty)
        try await waitForBrowser {
            if kind == "prompts" { let count = await f.connection.promptListStarts; return f.session.promptsLoaded && count >= 2 }
            let count = await f.connection.listStarts; return f.session.hasLoaded && count >= 2
        }
        #expect(!f.session.closed)
        #expect(f.session.listChanged)
        if kind == "prompts" { #expect(f.session.selectedPrompt == nil && f.session.promptResult == nil) }
        else { #expect(f.session.selected == nil && !f.session.hasRead) }
    }

    @Test @MainActor func inactiveResourceListChangeDoesNotRevokePromptResult() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        try await fetchReviewedPrompt(f)
        f.connection.changes.changed(.resources)
        #expect(f.model.insertMCPPromptJSON(f.session))
        try await waitForBrowser { !f.session.hasLoaded }
        #expect(f.session.promptResult != nil)
        f.session.changeSection(.resources)
        try await waitForBrowser { let count = await f.connection.listStarts; return f.session.hasLoaded && count >= 2 }
    }

    @Test @MainActor func promptListChangeDuringStagingRejectsOldTurns() async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        f.connection.changes.changed(.prompts); gate.release()
        #expect(await task.value == .stale)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
    }
    @Test(arguments: ["prompt", "resource"])
    @MainActor func connectionRetirementImmediatelyRevokesDraftInsertion(kind: String) async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        if kind == "prompt" { try await fetchReviewedPrompt(f) }
        else {
            f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
            f.session.read(try #require(f.session.resources.first))
            try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
            f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
            try await waitForBrowser { f.session.hasRead }
        }
        #expect(!f.session.closed)
        f.connection.retirement.invalidate()
        let inserted = kind == "prompt" ? f.model.insertMCPPromptJSON(f.session) : f.model.insertMCPResourceJSON(f.session, index: 0)
        #expect(!inserted)
        #expect(f.model.draft.isEmpty)
    }

    @Test @MainActor func connectionRetirementBeforePromptCommitRejectsAllTurns() async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        f.connection.retirement.invalidate()
        gate.release()
        #expect(await task.value == .stale)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
    }

    @Test @MainActor func connectionRetirementDuringResourceAttachmentLeavesNoDraftClaim() async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, binary: Data([1, 2, 3, 4]), quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.hasRead }
        gate.arm()
        let task = Task { await f.model.attachMCPResource(f.session, index: 0) }
        try await waitForBrowser { gate.entered }
        f.connection.retirement.invalidate()
        gate.release()
        #expect(!(await task.value))
        #expect(f.model.pendingAttachments.isEmpty)
        #expect(f.model.draft.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        #expect(try await index.draftUploads(owner: owner).isEmpty)
    }
    @Test(arguments: ["en", "zh-Hant"]) @MainActor func promptInsertionAndSourceLabelsRender(language: String) async throws {
        let prompt = MCPPromptResult(messages: [
            .init(role: "user", content: .object(["type": .string("text"), "text": .string("Please review")])),
            .init(role: "assistant", content: .object(["type": .string("text"), "text": .string("Server example")]))
        ])
        let f = try await ResourceBrowserHarness.make(composer: true, promptOverride: prompt)
        defer { f.cleanup() }
        try await fetchReviewedPrompt(f)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .inserted)
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 740)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 740), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Insert prompt turns"))
                #expect(text.contains("Please review"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "prompt-turns-browser-\(language).png"))
            }
        }
        let conversation = try #require(f.model.selectedConversation)
        let message = try #require(conversation.messages.last)
        try await withUIAsyncRenderTurn(language: language) {
            let content = TranscriptMessageView(message: message, conversation: conversation, onJumpToMessage: { _ in })
                .environmentObject(f.model).environment(\.locale, Locale(identifier: language))
                .frame(width: 620, height: 380).background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 380), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("MCP prompt message")); #expect(text.contains("Server example"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "prompt-turns-transcript-\(language).png"))
            }
        }
    }

    @Test @MainActor func promptTurnsPreserveRolesMediaAndProvenanceThroughTheOfflineProvider() async throws {
        let prompt = MCPPromptResult(description: "Synthetic prompt", messages: [
            .init(role: "user", content: .object(["type": .string("text"), "text": .string("First human prompt")])),
            .init(role: "assistant", content: .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("AQID")])),
            .init(role: "user", content: .object(["type": .string("resource"), "resource": .object([
                "uri": .string("fixture://document"), "mimeType": .string("text/plain"), "text": .string("Source contents")])])),
            .init(role: "assistant", content: .object(["type": .string("resource_link"), "name": .string("Reference"),
                "uri": .string("fixture://reference")])),
            .init(role: "user", content: .object(["type": .string("audio"), "mimeType": .string("audio/wav"), "data": .string("BAUG")])),
            .init(role: "assistant", content: .object(["type": .string("resource"), "resource": .object([
                "uri": .string("fixture://report"), "mimeType": .string("application/pdf"), "blob": .string("BwgJ")])]))
        ])
        let f = try await ResourceBrowserHarness.make(composer: true, promptOverride: prompt)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image, .audio, .document]))]
        f.model.draft = "A later human question"
        try await fetchReviewedPrompt(f)
        #expect(f.model.selectedConversation?.messages.isEmpty == true)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .inserted)
        #expect(f.model.draft == "A later human question")
        let transcript = try #require(f.model.selectedConversation?.messages)
        #expect(transcript.map(\.role) == [.user, .assistant, .user, .assistant, .user, .assistant])
        let reactionDirectory = DirectReactionDirectory(conversation: try #require(f.model.selectedConversation), historyComplete: true)
        #expect(transcript.filter { $0.role == .user }.allSatisfy { !reactionDirectory.contains($0.id) })
        #expect(transcript[0].text == "First human prompt")
        let embedded = try #require(try JSONSerialization.jsonObject(with: Data(transcript[2].text.utf8)) as? [String: Any])
        #expect(embedded["uri"] as? String == "fixture://document")
        #expect(embedded["text"] as? String == "Source contents")
        let link = try #require(try JSONSerialization.jsonObject(with: Data(transcript[3].text.utf8)) as? [String: Any])
        #expect(link["uri"] as? String == "fixture://reference")
        for (index, message) in transcript.enumerated() {
            let source = try #require(message.mcpPromptSource)
            #expect(source.server == "fixture" && source.prompt == "review")
            #expect(source.promptDescription == (index == 0 ? "Synthetic prompt" : nil))
            #expect(source.index == index && source.count == prompt.messages.count)
            #expect(try JSONDecoder().decode(MCPJSONValue.self, from: Data(source.originalContentJSON.utf8)) == prompt.messages[index].content)
        }
        let store = AttachmentStore(rootURL: f.root.appending(path: "attachments"))
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        for (position, bytes) in [(1, Data([1, 2, 3])), (4, Data([4, 5, 6])), (5, Data([7, 8, 9]))] {
            let attachment = try #require(transcript[position].attachments.first)
            #expect(try await store.data(for: attachment) == bytes)
            #expect(try await index.isReferenced(blobID: attachment.id,
                owner: .init(conversationID: conversation.id, messageID: transcript[position].id)))
        }
        let persisted = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(persisted.messages.map(\.id) == transcript.map(\.id))
        #expect(persisted.messages.map(\.role) == transcript.map(\.role))
        #expect(persisted.messages.compactMap(\.mcpPromptSource).count == prompt.messages.count)
        let probe = ResourceComposerProbe()
        await f.model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        #expect(await probe.requests.isEmpty)
        await f.model.sendButtonTapped()
        try await waitForBrowser { !(await probe.requests.isEmpty) }
        let request = try #require(await probe.requests.first)
        let userAndAssistant = request.messages.filter { $0.role == .user || $0.role == .assistant }
        #expect(userAndAssistant.map(\.role) == [.user, .assistant, .user, .assistant, .user, .assistant, .user])
        #expect(userAndAssistant.last?.text == "A later human question")
        #expect(request.attachmentsByMessageID[transcript[1].id]?.first?.data == Data([1, 2, 3]))
        #expect(request.attachmentsByMessageID[transcript[4].id]?.first?.data == Data([4, 5, 6]))
        #expect(request.attachmentsByMessageID[transcript[5].id]?.first?.data == Data([7, 8, 9]))
        #expect(await f.connection.promptReplies == 1)
        #expect(await f.connection.readStarts.isEmpty)
        try await waitForBrowser { !f.model.isConversationWorking(conversation.id) }
    }

    @Test @MainActor func unsupportedPromptMediaDoesNotInsertAnyTurns() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text]))]
        try await fetchReviewedPrompt(f)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .unsupported)
        #expect(f.model.selectedConversation?.messages.isEmpty == true)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
    }

    @Test @MainActor func promptInsertionPreservesTextBeyondThePreviewLimit() async throws {
        let text = String(repeating: "\u{1F642}", count: 100_001)
        let prompt = MCPPromptResult(messages: [.init(role: "user", content: .object([
            "type": .string("text"), "text": .string(text)]))])
        let f = try await ResourceBrowserHarness.make(composer: true, promptOverride: prompt)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        try await fetchReviewedPrompt(f)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .inserted)
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.count == 1)
        #expect(saved.messages.first?.text == text)
        let source = try #require(saved.messages.first?.mcpPromptSource)
        let original = try JSONDecoder().decode(MCPJSONValue.self, from: Data(source.originalContentJSON.utf8))
        #expect(original.objectValue?["text"]?.stringValue == text)
    }

    @Test @MainActor func anotherAccountsBoundConversationCannotOpenComposerBrowser() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        let id = try #require(f.model.selection)
        let index = try #require(f.model.conversations.firstIndex(where: { $0.id == id }))
        f.model.conversations[index].agentBinding = .init(accountID: "another-account", agentID: UUID())
        #expect(f.session.closed)
        let definition = try #require(f.model.mcpAccountDefinitions.first)
        let slot = try #require(definition.accounts.first)
        #expect(f.model.makeMCPResourceBrowser(definition: definition, slot: slot, conversationID: id) == nil)
    }

    @Test(arguments: [false, true]) @MainActor func modelCatalogChangesRevokePromptMediaStaging(restored: Bool) async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text]))]
        if restored {
            f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        }
        gate.release()
        #expect(await task.value == .stale)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.uploads().isEmpty)
    }

    @Test(arguments: ["missing-mime", "bad-base64", "unknown-content"]) @MainActor
    func malformedPromptContentRejectsTheWholeBatch(kind: String) async throws {
        let content: MCPJSONValue
        switch kind {
        case "missing-mime":
            content = .object(["type": .string("resource"), "resource": .object([
                "uri": .string("fixture://blob"), "blob": .string("AQID")])])
        case "bad-base64":
            content = .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("not base64!")])
        default: content = .object(["type": .string("unsupported"), "text": .string("Do not drop me")])
        }
        let prompt = MCPPromptResult(messages: [
            .init(role: "user", content: .object(["type": .string("text"), "text": .string("First turn")])),
            .init(role: "assistant", content: content)
        ])
        let f = try await ResourceBrowserHarness.make(composer: true, promptOverride: prompt)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image, .document]))]
        try await fetchReviewedPrompt(f)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .unsupported)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
    }

    @Test(arguments: ["conversation", "content", "close", "policy", "account", "binding", "model", "working", "message", "title"]) @MainActor
    func promptInsertionRevocationBeforeCommitLeavesNoTurnsOrUploads(reason: String) async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        switch reason {
        case "conversation": f.model.addConversation()
        case "content": f.session.setPromptArgument("changed", for: "code")
        case "close": f.model.releaseMCPResourceBrowser(f.session)
        case "policy": await f.model.setMCPPermissionMode(.never, serverIdentifier: "fixture")
        case "binding":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].agentBinding = .init(accountID: "local", agentID: UUID())
            f.model.conversations[i].agentBinding = conversation.agentBinding
        case "model":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].modelID = "different-model"
            f.model.conversations[i].modelID = conversation.modelID
        case "working":
            f.model.running.insert(conversation.id)
            f.model.running.remove(conversation.id)
        case "message":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].messages.append(.init(role: .user, text: "Transient local change"))
            f.model.conversations[i].messages.removeLast()
        case "title":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].title = "Transient title"
            f.model.conversations[i].title = conversation.title
        default: await f.model.cancelAutoReviewApprovals(nextAccountID: "other-test-account")
        }
        gate.release()
        #expect(await task.value == .stale)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.uploads().isEmpty)
    }

    @Test @MainActor func concurrentTranscriptChangeRejectsTheEntirePromptBatch() async throws {
        let prompt = MCPPromptResult(messages: [.init(role: "user", content: .object([
            "type": .string("text"), "text": .string("Reviewed prompt")]))])
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate, promptOverride: prompt)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        var changed = try #require(try await store.conversation(id: conversation.id))
        let external = ChatMessage(role: .user, text: "Concurrent local edit")
        changed.messages.append(external)
        try await store.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true)
        gate.release()
        #expect(await task.value == .failed)
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.map(\.id) == [external.id])
        #expect(saved.messages.first?.text == "Concurrent local edit")
    }

    @Test @MainActor func localMessageAfterPromptCommitStaysAfterThePromptInMemory() async throws {
        let prompt = MCPPromptResult(messages: [.init(role: "user", content: .object([
            "type": .string("text"), "text": .string("Committed prompt")]))])
        let gate = ResourceAttachmentQuotaGate(point: .afterCommitPersist)
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate, promptOverride: prompt)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        try await fetchReviewedPrompt(f)
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
        let local = ChatMessage(role: .user, text: "Later local message")
        f.model.conversations[i].messages.append(local)
        gate.release()
        #expect(await task.value == .inserted)
        #expect(f.model.selectedConversation?.messages.map(\.text) == ["Committed prompt", "Later local message"])
        let canonical = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
            .canonicalConversationWithIncarnation(id: conversation.id)?.conversation)
        #expect(canonical.messages.map(\.text) == ["Committed prompt"])
    }

    @Test @MainActor func insertingPromptRetainsCanonicalAddressesOnExistingMessages() async throws {
        let prompt = MCPPromptResult(messages: [.init(role: "user", content: .object([
            "type": .string("text"), "text": .string("Reviewed prompt")]))])
        let f = try await ResourceBrowserHarness.make(composer: true, promptOverride: prompt)
        defer { f.cleanup() }
        let original = try #require(f.model.selectedConversation)
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        var old = try #require(try await store.conversation(id: original.id))
        old.messages = [.init(role: .user, text: "Earlier question"), .init(role: .assistant, text: "Earlier answer")]
        try await store.upsert(old, replacingLoadedMessageIDs: [], historyComplete: true)
        let canonical = try #require(try await store.conversation(id: original.id))
        let i = try #require(f.model.conversations.firstIndex(where: { $0.id == original.id }))
        f.model.conversations[i].messages = canonical.messages
        try await fetchReviewedPrompt(f)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .inserted)
        let saved = try #require(try await store.conversation(id: original.id))
        let addresses = saved.messages.prefix(2).map(\.shortAddress)
        #expect(addresses.allSatisfy { $0 != nil })
        #expect(f.model.selectedConversation?.messages.prefix(2).map(\.shortAddress) == addresses)
        for message in saved.messages {
            #expect(f.model.selectedConversation?.messageAddressReservations[message.id.uuidString] == message.shortAddress)
        }
        let probe = ResourceComposerProbe()
        await f.model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: original.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: original.modelID, probe: probe))
        f.model.draft = "Continue"
        await f.model.sendButtonTapped()
        try await waitForBrowser { !(await probe.requests.isEmpty) }
        try await waitForBrowser { !f.model.isConversationWorking(original.id) }
        let after = try #require(try await store.conversation(id: original.id))
        #expect(after.messages.prefix(2).map(\.shortAddress) == addresses)
    }

    @Test @MainActor func staleSendAddressConflictRestoresDraftAndDoesNotInvokeProvider() async throws {
        let root = TestScratch.directory.appending(path: "filicon-prompt-stale-send-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        #expect(conversation.id == initial.id)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        model.draft = "Unsent local text"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Unsent local text" }
        gate.arm()
        await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        let other = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let snapshot = try #require(try await other.conversationWithIncarnation(id: conversation.id))
        let prompt = ChatMessage(role: .user, text: "Server prompt")
        _ = try await other.appendReviewedPrompt([prompt], to: snapshot.conversation, recreationToken: snapshot.recreationToken)
        gate.release()
        try await waitForBrowser { model.errorMessage == PersistenceError.messageAddressConflict.localizedDescription }
        #expect(model.draft == "Unsent local text")
        #expect(await probe.requests.isEmpty)
        let saved = try #require(try await other.conversation(id: conversation.id))
        #expect(saved.messages.map(\.text) == ["Earlier", "Server prompt"])
    }

    @Test(arguments: ["bind-local", "bind-foreign", "hidden"])
    @MainActor func staleSendDoesNotOverwriteConcurrentOwnership(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-owner-race-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        model.draft = "Unsent local text"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Unsent local text" }
        gate.arm()
        await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        let peer = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var changed = try #require(try await peer.conversation(id: conversation.id))
        if mode == "hidden" { changed.hiddenAt = Date() }
        else { changed.agentBinding = .init(accountID: mode == "bind-local" ? "local" : "another-account", agentID: UUID()) }
        try await peer.upsert(changed, replacingLoadedMessageIDs: Set(changed.messages.map(\.id)), historyComplete: true)
        let committed = try #require(try await peer.conversation(id: conversation.id))
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        #expect(model.draft == "Unsent local text")
        #expect(model.errorMessage == l10n("This conversation's owner or visibility changed. Reload the conversation before sending."))
        #expect(await probe.requests.isEmpty)
        let saved = try #require(try await peer.conversation(id: conversation.id))
        #expect(saved.agentBinding == committed.agentBinding)
        #expect(saved.hiddenAt == committed.hiddenAt)
        #expect(saved.messages.map(\.text) == ["Earlier"])
    }

    @Test(arguments: ["binding", "binding-aba", "hidden", "hidden-aba", "provider", "model", "model-aba", "reasoning", "stop", "title"])
    @MainActor func localChangesDuringSendReservationCannotPublishOldInput(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-local-race-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        model.draft = "Unsent local text"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Unsent local text" }
        gate.arm()
        await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        let i = try #require(model.conversations.firstIndex(where: { $0.id == conversation.id }))
        switch mode {
        case "binding", "binding-aba":
            model.conversations[i].agentBinding = .init(accountID: "local", agentID: UUID())
            if mode == "binding-aba" { model.conversations[i].agentBinding = conversation.agentBinding }
        case "hidden", "hidden-aba":
            model.conversations[i].hiddenAt = Date()
            if mode == "hidden-aba" { model.conversations[i].hiddenAt = conversation.hiddenAt }
        case "provider": model.conversations[i].providerID = "changed-provider"
        case "model", "model-aba":
            model.conversations[i].modelID = "changed-model"
            if mode == "model-aba" { model.conversations[i].modelID = conversation.modelID }
        case "reasoning": model.conversations[i].reasoningEffort = .high
        case "title": model.conversations[i].title = "Unrelated local title"
        default: model.cancel()
        }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        let saved = try #require(try await store.conversation(id: conversation.id))
        if mode == "title" {
            #expect(model.draft.isEmpty)
            #expect(await probe.requests.count == 1)
            #expect(saved.messages.contains { $0.text == "Unsent local text" })
        } else {
            #expect(model.draft == "Unsent local text")
            #expect(await probe.requests.isEmpty)
            #expect(saved.messages.map(\.text) == ["Earlier"])
        }
    }

    @Test(arguments: ["binding-aba", "hidden-aba", "model-aba", "capabilities-aba", "stop"])
    @MainActor func localRevocationAfterSendCommitPreservesDurableMessageWithoutInference(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-local-after-commit-\(UUID())")
        let gate = ResourceAttachmentQuotaGate(point: .afterCommitPersist)
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) },
                             quotaReconciliationTick: { try await Task.sleep(for: .milliseconds(20)) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        await model.refreshModels()
        model.draft = "Already committed"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Already committed" }
        gate.arm()
        await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        let before = try #require(try await store.canonicalConversationWithIncarnation(id: conversation.id)?.conversation)
        #expect(before.messages.filter { $0.text == "Already committed" }.count == 1)
        let assistantID = try #require(before.messages.last(where: { $0.role == .assistant })?.id)
        let i = try #require(model.conversations.firstIndex(where: { $0.id == conversation.id }))
        switch mode {
        case "binding-aba":
            model.conversations[i].agentBinding = .init(accountID: "local", agentID: UUID())
            model.conversations[i].agentBinding = conversation.agentBinding
        case "hidden-aba":
            model.conversations[i].hiddenAt = Date()
            model.conversations[i].hiddenAt = conversation.hiddenAt
        case "model-aba":
            model.conversations[i].modelID = "changed-model"
            model.conversations[i].modelID = conversation.modelID
        case "capabilities-aba":
            let original = try #require(model.selectedModel)
            var changed = original; changed.capabilities = .init(inputModalities: [.text])
            model.availableModels = [changed]
            model.availableModels = [original]
        default: model.cancel()
        }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        #expect(await probe.requests.isEmpty)
        #expect(model.draft.isEmpty)
        try await waitForBrowser {
            (try? await store.canonicalConversationWithIncarnation(id: conversation.id)?.conversation.messages
                .first(where: { $0.id == assistantID })?.deliveryStatus) == .failed
        }
        let after = try #require(try await store.canonicalConversationWithIncarnation(id: conversation.id)?.conversation)
        #expect(after.messages.filter { $0.text == "Already committed" }.count == 1)
        #expect(after.messages.first(where: { $0.id == assistantID })?.deliveryStatus == .failed)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        let recovered = try #require(reopened.conversations.first(where: { $0.id == conversation.id }))
        #expect(recovered.messages.filter { $0.text == "Already committed" }.count == 1)
        #expect(recovered.messages.first(where: { $0.id == assistantID })?.deliveryStatus == .failed)
    }

    @Test(arguments: ["hide", "model", "hide-and-rename"])
    @MainActor func settingsSaveDuringReservedSendCannotPersistCancelledMessages(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-settings-race-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let question = try AgentQuestion.parse(Data(#"{"prompt":"Continue?","options":[{"label":"Yes"}],"dismissOnMoveOn":true}"#.utf8))
        let card = TranscriptCard(lifecycle: .pending, payload: .widget(.init(title: question.prompt, widgetKind: "choice",
            question: .init(question: question, accountID: "local", memberIDs: []))))
        let initial = Conversation(messages: [.init(role: .user, text: "Earlier"),
            .init(role: .assistant, text: "Question", transcriptCards: [card])])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        model.draft = "Must stay in draft"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Must stay in draft" }
        gate.arm()
        await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        if mode == "hide-and-rename" { model.renameConversation(id: conversation.id, title: "User rename") }
        if mode != "model" { model.setConversationHidden(id: conversation.id, hidden: true) }
        else { model.updateRoute(providerID: conversation.providerID, modelID: "different-model") }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        try await waitForBrowser {
            guard let saved = try? await store.conversation(id: conversation.id) else { return false }
            return mode != "model" ? saved.hiddenAt != nil && (mode != "hide-and-rename" || saved.title == "User rename") : saved.modelID == "different-model"
        }
        #expect(await probe.requests.isEmpty)
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.messages.map(\.text) == ["Earlier", "Question"])
        #expect(saved.title == (mode == "hide-and-rename" ? "User rename" : "New conversation"))
        #expect(saved.messages.last?.transcriptCards.first?.directQuestion?.isPending == true)
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Must stay in draft" }
    }

    @Test(arguments: ["hide", "model"])
    @MainActor func settingsSaveAfterSendCommitKeepsCommittedQuestionAndMessage(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-settings-after-\(UUID())")
        let gate = ResourceAttachmentQuotaGate(point: .afterCommitPersist)
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let question = try AgentQuestion.parse(Data(#"{"prompt":"Continue?","options":[{"label":"Yes"}],"dismissOnMoveOn":true}"#.utf8))
        let card = TranscriptCard(lifecycle: .pending, payload: .widget(.init(title: question.prompt, widgetKind: "choice",
            question: .init(question: question, accountID: "local", memberIDs: []))))
        let initial = Conversation(messages: [.init(role: .user, text: "Earlier"),
            .init(role: .assistant, text: "Question", transcriptCards: [card])])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        model.draft = "Already committed"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: conversation.id, accountID: "local")) == "Already committed" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        let before = try #require(try await store.canonicalConversationWithIncarnation(id: conversation.id)?.conversation)
        #expect(before.messages.filter { $0.text == "Already committed" }.count == 1)
        #expect(before.messages.first(where: { $0.text == "Question" })?.transcriptCards.first?.directQuestion?.isPending == false)
        if mode == "hide" { model.setConversationHidden(id: conversation.id, hidden: true) }
        else { model.updateRoute(providerID: conversation.providerID, modelID: "different-model") }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        try await waitForBrowser {
            guard let saved = try? await store.conversation(id: conversation.id) else { return false }
            return mode == "hide" ? saved.hiddenAt != nil : saved.modelID == "different-model"
        }
        #expect(await probe.requests.isEmpty)
        let after = try #require(try await store.conversation(id: conversation.id))
        #expect(after.messages.filter { $0.text == "Already committed" }.count == 1)
        #expect(after.messages.first(where: { $0.text == "Question" })?.transcriptCards.first?.directQuestion?.isPending == false)
        #expect(after.title == "Already committed")
    }

    @Test @MainActor func sendPreparationDoesNotBlockAnotherConversationSave() async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-other-conversation-\(UUID())")
        let gate = ResourceBrowserGate()
        defer { Task { await gate.release() }; try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let active = Conversation(title: "Active", updatedAt: Date())
        let other = Conversation(title: "Other", updatedAt: Date().addingTimeInterval(-100))
        try await store.save([active, other])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             directSendPreparationCheckpoint: { _ in await gate.wait() })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        #expect(model.selection == active.id)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: active.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: active.modelID, probe: probe))
        model.draft = "Continue active"
        await model.sendButtonTapped()
        try await waitForBrowser { await gate.entered }
        model.renameConversation(id: other.id, title: "Other saved independently")
        try await waitForBrowser { (try? await store.conversation(id: other.id))?.title == "Other saved independently" }
        #expect(model.isConversationWorking(active.id))
        #expect(await probe.requests.isEmpty)
        await gate.release()
        try await waitForBrowser { !model.isConversationWorking(active.id) }
        #expect(await probe.requests.count == 1)
        #expect((try await store.conversation(id: active.id))?.messages.contains { $0.text == "Continue active" } == true)
    }

    @Test @MainActor func deletingConversationWhileSaveWaitsCannotRestoreItsProvisionalMessages() async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-delete-waiter-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: initial.modelID, probe: probe))
        model.draft = "Must not reappear"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Must not reappear" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        model.renameConversation(id: initial.id, title: "Queued rename")
        model.deleteConversation(id: initial.id)
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        try await waitForBrowser { (try? await store.conversation(id: initial.id)) == nil }
        #expect(await probe.requests.isEmpty)
        #expect(!model.conversations.contains { $0.id == initial.id })
        #expect(try await store.conversation(id: initial.id) == nil)
    }

    @Test(arguments: ["stop-before", "model-before", "stop-after", "model-after"])
    @MainActor func attachmentSurvivesSendRevocationAtItsDurabilityBoundary(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-attachment-fence-\(UUID())")
        let committed = mode.hasSuffix("after")
        let gate = ResourceAttachmentQuotaGate(point: committed ? .afterCommitPersist : .afterReservationPersist)
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             quotaFaultInjector: { gate.inject($0) },
                             quotaReconciliationTick: { try await Task.sleep(for: .milliseconds(20)) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: initial.modelID, probe: probe))
        await model.refreshModels()
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/j44AAAAASUVORK5CYII="))
        let image = root.appending(path: "source.png")
        try bytes.write(to: image)
        model.importAttachments([image])
        try await waitForBrowser { !model.isImportingAttachments && !model.pendingAttachments.isEmpty }
        let attachment = try #require(model.pendingAttachments.first)
        model.draft = "Image to preserve"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Image to preserve" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        if mode.hasPrefix("stop") { model.cancel() }
        else {
            let i = try #require(model.conversations.firstIndex(where: { $0.id == initial.id }))
            model.conversations[i].modelID = "different-model"
        }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        #expect(await probe.requests.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let storage = AttachmentStore(rootURL: root.appending(path: "attachments"))
        if committed {
            try await waitForBrowser { (try? await index.referenceCount(blobID: attachment.id)) == 1 }
            try await waitForBrowser {
                (try? await store.conversation(id: initial.id))?.messages.last(where: { $0.role == .assistant })?.deliveryStatus == .failed
            }
            let saved = try #require(try await store.conversation(id: initial.id))
            #expect(saved.messages.filter { $0.text == "Image to preserve" }.count == 1)
            #expect(saved.messages.first(where: { $0.text == "Image to preserve" })?.attachments.map(\.id) == [attachment.id])
            #expect(model.draft.isEmpty)
        } else {
            let owner = AttachmentDraftOwner(accountID: "local", conversationID: initial.id)
            try await waitForBrowser { (try? await index.draftUploads(owner: owner))?.contains { $0.upload.metadata.id == attachment.id && $0.sendingMessageID == nil } == true }
            #expect(model.draft == "Image to preserve")
            #expect(model.pendingAttachments.map(\.id) == [attachment.id])
            #expect((try await store.conversation(id: initial.id))?.messages.map(\.text) == ["Earlier"])
        }
        #expect(try await storage.data(for: attachment) == bytes)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        if committed {
            let saved = try #require(reopened.conversations.first(where: { $0.id == initial.id }))
            #expect(saved.messages.filter { $0.text == "Image to preserve" }.count == 1)
            #expect(saved.messages.first(where: { $0.text == "Image to preserve" })?.attachments.map(\.id) == [attachment.id])
        } else {
            try await waitForBrowser { reopened.pendingAttachments.contains { $0.id == attachment.id } }
            #expect(reopened.draft == "Image to preserve")
            #expect(try await storage.data(for: attachment) == bytes)
        }
    }

    @Test @MainActor func cancelledSendPreservesBothOriginalAndNewDraft() async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-draft-overlap-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: initial.modelID, probe: probe))
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        model.draft = "Original pending text"
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Original pending text" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        model.draft = "New text typed during send"
        model.cancel(); gate.release()
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        try await waitForBrowser {
            (try? await drafts.preservedDrafts(for: initial.id, accountID: "local"))?.contains { $0.draft.text == "Original pending text" } == true
        }
        #expect(model.draft == "New text typed during send")
        #expect((try await drafts.draft(for: initial.id, accountID: "local")) == "New text typed during send")
        #expect(await probe.requests.isEmpty)
        #expect((try await store.conversation(id: initial.id))?.messages.map(\.text) == ["Earlier"])
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        #expect(reopened.draft == "New text typed during send")
        #expect((try await drafts.preservedDrafts(for: initial.id, accountID: "local")).contains { $0.draft.text == "Original pending text" })
    }

    @Test(arguments: ["removed", "capabilities", "capabilities-aba", "unrelated"])
    @MainActor func selectedModelCatalogChangeDuringAttachmentSendIsRevalidated(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-model-catalog-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: initial.modelID, probe: probe))
        await model.refreshModels()
        let selected = try #require(model.selectedModel)
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/j44AAAAASUVORK5CYII="))
        let image = root.appending(path: "source.png"); try bytes.write(to: image)
        model.importAttachments([image])
        try await waitForBrowser { !model.isImportingAttachments && !model.pendingAttachments.isEmpty }
        let attachment = try #require(model.pendingAttachments.first)
        model.draft = "Review image"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Review image" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        var changed = selected
        changed.capabilities = .init(inputModalities: [.text])
        if mode == "removed" { model.availableModels = [] }
        else if mode == "unrelated" { model.availableModels = [selected, .init(id: "unrelated-model")] }
        else {
            model.availableModels = [changed]
            if mode == "capabilities-aba" { model.availableModels = [selected] }
        }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        let saved = try #require(try await store.conversation(id: initial.id))
        if mode == "unrelated" {
            #expect(await probe.requests.count == 1)
            #expect(saved.messages.contains { $0.text == "Review image" })
        } else {
            #expect(await probe.requests.isEmpty)
            #expect(model.draft == "Review image")
            #expect(model.pendingAttachments.map(\.id) == [attachment.id])
            #expect(saved.messages.map(\.text) == ["Earlier"])
        }
    }

    @Test(arguments: ["same-chat", "same-chat-aba", "other-chat", "different-provider"])
    @MainActor func actualCatalogRefreshFencesOnlyAffectedProviderModels(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-catalog-refresh-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Active", messages: [.init(role: .user, text: "Earlier")], updatedAt: Date())
        let other = Conversation(title: "Other", providerID: mode == "different-provider" ? "other-fixture" : initial.providerID,
            modelID: mode == "different-provider" ? "other-model" : initial.modelID, updatedAt: Date().addingTimeInterval(-100))
        try await store.save([initial, other])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        #expect(model.selection == initial.id)
        let probe = ResourceComposerProbe()
        let supported = AIModel(id: initial.modelID, capabilities: .init(inputModalities: [.text, .image]))
        let catalog = ResourceMutableModelCatalog([supported])
        await model.registry.register(ResourceMutableCatalogProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            catalog: catalog, probe: probe))
        if mode == "different-provider" {
            await model.registry.register(ResourceComposerProvider(
                descriptor: .init(id: other.providerID, displayName: "Other offline test", requiresAPIKey: false, supportsToolCalling: false),
                modelID: other.modelID, probe: probe))
        }
        await model.refreshModels(forceRefresh: true)
        #expect(model.selectedModel?.capabilities.inputModalities.contains(.image) == true)
        let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/j44AAAAASUVORK5CYII="))
        let image = root.appending(path: "source.png"); try bytes.write(to: image)
        model.importAttachments([image])
        try await waitForBrowser { !model.isImportingAttachments && !model.pendingAttachments.isEmpty }
        model.draft = "Review image"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Review image" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        if mode != "different-provider" {
            var changed = supported; changed.capabilities = .init(inputModalities: [.text])
            await catalog.replace([changed])
        }
        if mode == "other-chat" || mode == "different-provider" { model.selectRoute(.conversation(other.id)) }
        await model.refreshModels(forceRefresh: true)
        if mode == "same-chat-aba" {
            await catalog.replace([supported])
            await model.refreshModels(forceRefresh: true)
        }
        gate.release()
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        let saved = try #require(try await store.conversation(id: initial.id))
        if mode == "different-provider" {
            #expect(await probe.requests.count == 1)
            #expect(saved.messages.contains { $0.text == "Review image" })
        } else {
            #expect(await probe.requests.isEmpty)
            #expect(!saved.messages.contains { $0.text == "Review image" })
            try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Review image" }
        }
    }

    @Test @MainActor func catalogReasoningResetWaitsForCancelledSendWithoutSavingItsProvisionalMessages() async throws {
        let root = TestScratch.directory.appending(path: "filicon-send-reasoning-refresh-\(UUID())")
        let gate = ResourceAttachmentQuotaGate()
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { gate.inject($0) })
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let probe = ResourceComposerProbe()
        let supported = AIModel(id: initial.modelID, capabilities: .init(inputModalities: [.text], reasoningEfforts: [.disabled, .high]))
        let catalog = ResourceMutableModelCatalog([supported])
        await model.registry.register(ResourceMutableCatalogProvider(
            descriptor: .init(id: initial.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            catalog: catalog, probe: probe))
        await model.refreshModels(forceRefresh: true)
        model.setReasoningEffort(.high)
        try await waitForBrowser { (try? await store.conversation(id: initial.id))?.reasoningEffort == .high }
        #expect(model.selectedConversation?.reasoningEffort == .high)
        model.draft = "Do not publish"
        let drafts = ComposerDraftStore(url: root.appending(path: "composer-drafts.json"))
        try await waitForBrowser { (try? await drafts.draft(for: initial.id, accountID: "local")) == "Do not publish" }
        gate.arm(); await model.sendButtonTapped()
        try await waitForBrowser { gate.entered }
        var changed = supported; changed.capabilities = .init(inputModalities: [.text])
        await catalog.replace([changed])
        let refresh = Task { await model.refreshModels(forceRefresh: true) }
        try await waitForBrowser { model.selectedConversation?.reasoningEffort == .disabled }
        gate.release()
        await refresh.value
        try await waitForBrowser { !model.isConversationWorking(initial.id) }
        let saved = try #require(try await store.conversation(id: initial.id))
        #expect(saved.reasoningEffort == .disabled)
        #expect(saved.messages.map(\.text) == ["Earlier"])
        #expect(model.draft == "Do not publish")
        #expect(await probe.requests.isEmpty)
    }

    @Test @MainActor func sendRefreshesCompleteHistoryBeforeCallingProvider() async throws {
        let root = TestScratch.directory.appending(path: "filicon-prompt-refresh-send-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: [.init(role: .user, text: "Earlier")])
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let conversation = try #require(model.selectedConversation)
        #expect(!model.selectedConversationHasOlderMessages)
        let probe = ResourceComposerProbe()
        await model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        let peer = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let snapshot = try #require(try await peer.conversationWithIncarnation(id: conversation.id))
        let prompt = ChatMessage(role: .assistant, text: "Server prompt example")
        _ = try await peer.appendReviewedPrompt([prompt], to: snapshot.conversation, recreationToken: snapshot.recreationToken)
        model.draft = "Later question"
        await model.sendButtonTapped()
        try await waitForBrowser { !(await probe.requests.isEmpty) }
        let request = try #require(await probe.requests.first)
        #expect(request.messages.filter { $0.role == .user || $0.role == .assistant }.map(\.text)
            == ["Earlier", "Server prompt example", "Later question"])
        try await waitForBrowser { !model.isConversationWorking(conversation.id) }
        let saved = try #require(try await peer.conversation(id: conversation.id))
        #expect(saved.messages.prefix(3).map(\.text) == ["Earlier", "Server prompt example", "Later question"])
    }

    @Test @MainActor func loadingFullHistoryPlacesConcurrentPromptAfterExistingTurns() async throws {
        let root = TestScratch.directory.appending(path: "filicon-prompt-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: (0..<150).map { .init(role: .user, text: "Earlier \($0)") })
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == initial.id }))
        #expect(model.selectedConversationHasOlderMessages)
        #expect(model.conversations[ci].messages.count == 100)
        let editedID = model.conversations[ci].messages[0].id
        let removedID = model.conversations[ci].messages[1].id
        model.conversations[ci].messages[0].text = "Local edit"
        model.conversations[ci].messages.remove(at: 1)
        let local = ChatMessage(role: .user, text: "Unsaved local message")
        model.conversations[ci].messages.append(local)
        let peer = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let snapshot = try #require(try await peer.conversationWithIncarnation(id: initial.id))
        let prompt = ChatMessage(role: .assistant, text: "Concurrent prompt example")
        let appended = try await peer.appendReviewedPrompt([prompt], to: snapshot.conversation, recreationToken: snapshot.recreationToken)
        try await model.loadAllMessages(for: initial.id)
        let current = try #require(model.selectedConversation)
        #expect(current.messages.first?.text == "Earlier 0")
        #expect(current.messages.first(where: { $0.id == editedID })?.text == "Local edit")
        #expect(!current.messages.contains(where: { $0.id == removedID }))
        #expect(current.messages.suffix(2).map(\.id) == [prompt.id, local.id])
        let canonicalAddress = try #require(appended.messages.first(where: { $0.id == editedID })?.shortAddress)
        #expect(current.messages.first(where: { $0.id == editedID })?.shortAddress == canonicalAddress)
        #expect(current.messageAddressReservations[editedID.uuidString] == canonicalAddress)
    }

    @Test(arguments: ["foreign-account", "same-account", "unbound", "hidden"])
    @MainActor func fullHistoryLoadRejectsExternallyChangedOwnership(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-prompt-history-owner-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var initial = Conversation(title: "Fixture", messages: (0..<150).map { .init(role: .user, text: "Earlier \($0)") })
        initial.agentBinding = .init(accountID: "local", agentID: UUID())
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        #expect(model.selectedConversationHasOlderMessages)
        let peer = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var rebound = try #require(try await peer.conversation(id: initial.id))
        switch mode {
        case "foreign-account": rebound.agentBinding = .init(accountID: "another-account", agentID: UUID())
        case "same-account": rebound.agentBinding = .init(accountID: "local", agentID: UUID())
        case "unbound": rebound.agentBinding = nil
        default: rebound.hiddenAt = Date()
        }
        rebound.messages.append(.init(role: .user, text: "Other account content"))
        try await peer.upsert(rebound, replacingLoadedMessageIDs: Set(initial.messages.map(\.id)), historyComplete: true)
        await #expect(throws: PersistenceError.conversationOwnershipChanged) { try await model.loadAllMessages(for: initial.id) }
        #expect(model.selectedConversation?.messages.contains(where: { $0.text == "Other account content" }) == false)
    }

    @Test @MainActor func fullHistoryLoadAllowsAnUnsavedLocalBindingChange() async throws {
        let root = TestScratch.directory.appending(path: "filicon-prompt-local-owner-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let initial = Conversation(title: "Fixture", messages: (0..<150).map { .init(role: .user, text: "Earlier \($0)") })
        try await store.save([initial])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == initial.id }))
        let binding = DirectConversationAgentBinding(accountID: "local", agentID: UUID())
        model.conversations[ci].agentBinding = binding
        try await model.loadAllMessages(for: initial.id)
        #expect(model.selectedConversation?.agentBinding == binding)
        #expect(model.selectedConversation?.messages.count == 150)
    }

    @Test @MainActor func failedTranscriptTransactionRollsBackEveryTurnAndStagedFile() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        var handle: OpaquePointer?
        try #require(sqlite3_open(f.root.appending(path: "conversations.sqlite3").path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        try #require(sqlite3_exec(handle, "CREATE TRIGGER reject_prompt BEFORE INSERT ON messages BEGIN SELECT RAISE(ABORT,'fixture'); END", nil, nil, nil) == SQLITE_OK)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .failed)
        let saved = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: conversation.id))
        #expect(saved.messages.isEmpty)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        #expect(try await index.uploads().isEmpty)
    }

    @Test @MainActor func committedPromptRetainsStagedMediaUntilStartupRepairsReferences() async throws {
        let fault = PromptReferenceFault()
        let f = try await ResourceBrowserHarness.make(composer: true, referenceFault: fault)
        defer { fault.set(false); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        try await fetchReviewedPrompt(f)
        fault.set(true)
        #expect(await f.model.insertMCPPromptTurns(f.session) == .storageRecoveryNeeded)
        let transcript = try #require(f.model.selectedConversation?.messages)
        #expect(transcript.count == 2)
        let attachment = try #require(transcript[1].attachments.first)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentReferenceOwner(conversationID: conversation.id, messageID: transcript[1].id)
        #expect(!(try await index.isReferenced(blobID: attachment.id, owner: owner)))
        #expect(try await index.uploads().count == 1)
        fault.set(false)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false,
                                mcpConnectionFactoryOverride: ResourceBrowserFactory(connection: f.connection))
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        #expect(try await index.isReferenced(blobID: attachment.id, owner: owner))
        let store = AttachmentStore(rootURL: f.root.appending(path: "attachments"))
        #expect(try await store.data(for: attachment) == Data([1, 2, 3]))
        #expect(reopened.conversations.first(where: { $0.id == conversation.id })?.messages.map(\.role) == [.user, .assistant])
    }

    @Test @MainActor func replicaWriteFailureReportsTheAlreadyCommittedPrompt() async throws {
        let prompt = MCPPromptResult(messages: [.init(role: "user", content: .object([
            "type": .string("text"), "text": .string("Durable reviewed prompt")]))])
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, quotaGate: gate, promptOverride: prompt)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        try await fetchReviewedPrompt(f)
        let directory = f.root.appending(path: "conversation-replicas").appending(path: conversation.id.uuidString.lowercased())
        #expect(FileManager.default.fileExists(atPath: directory.path))
        gate.arm()
        let task = Task { await f.model.insertMCPPromptTurns(f.session) }
        try await waitForBrowser { gate.entered }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        gate.release()
        #expect(await task.value == .storageRecoveryNeeded)
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let canonical = try #require(try await store.canonicalConversationWithIncarnation(id: conversation.id)?.conversation)
        #expect(canonical.messages.map(\.text) == ["Durable reviewed prompt"])
        #expect(f.model.selectedConversation?.messages.map(\.id) == canonical.messages.map(\.id))
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func composerResourceWindowRenders(language: String) async throws {
        let f = try await ResourceBrowserHarness.make(composer: true, binary: Data([1, 2, 3]))
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 740)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 740), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("resource JSON")); #expect(text.contains("file attachment"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "composer-resource-\(language).png"))
            }
        }
    }

    @Test @MainActor func binaryResourceUsesTheAttachmentStoreAndPreservesSource() async throws {
        let bytes = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])
        let f = try await ResourceBrowserHarness.make(composer: true, binary: bytes)
        defer { f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text]))]
        #expect(f.model.selectedModel != nil)
        #expect(!(await f.model.attachMCPResource(f.session, index: 0)))
        #expect(f.model.pendingAttachments.isEmpty && f.model.draft.isEmpty)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        #expect(await f.model.attachMCPResource(f.session, index: 0))
        let attachment = try #require(f.model.pendingAttachments.first)
        #expect(attachment.kind == .image)
        #expect(attachment.mimeType == "image/png")
        let store = AttachmentStore(rootURL: f.root.appending(path: "attachments"))
        #expect(try await store.data(for: attachment) == bytes)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        let claims = try await index.draftUploads(owner: owner)
        #expect(claims.count == 1)
        #expect(claims.first?.upload.metadata.id == attachment.id)
        #expect(claims.first?.upload.metadata.mimeType == attachment.mimeType)
        let source = try #require(try JSONSerialization.jsonObject(with: Data(f.model.draft.utf8)) as? [String: Any])
        #expect(source["kind"] as? String == "mcp_resource_attachment")
        #expect(source["identifier"] as? String == "fixture://alpha")
        let value = try #require(source["value"] as? [String: Any])
        #expect(value["contentURI"] as? String == "fixture://alpha")
        #expect((value["attachment"] as? [String: Any])?["id"] as? String == attachment.id)
        let prior = f.model.draft
        #expect(!(await f.model.attachMCPResource(f.session, index: 0)))
        #expect(f.model.pendingAttachments == [attachment])
        #expect(f.model.draft == prior)
        let probe = ResourceComposerProbe()
        await f.model.registry.register(ResourceComposerProvider(
            descriptor: .init(id: conversation.providerID, displayName: "Offline test", requiresAPIKey: false, supportsToolCalling: false),
            modelID: conversation.modelID, probe: probe))
        #expect(await probe.requests.isEmpty)
        await f.model.sendButtonTapped()
        try await waitForBrowser { !(await probe.requests.isEmpty) }
        let request = try #require(await probe.requests.first)
        let user = try #require(request.messages.last(where: { $0.role == .user }))
        #expect(user.text == prior)
        #expect(request.attachmentsByMessageID[user.id]?.first?.data == bytes)
        #expect(await f.connection.readStarts == ["fixture://alpha"])
        try await waitForBrowser { !f.model.isConversationWorking(conversation.id) }
    }

    @Test(arguments: ["conversation", "content", "close", "policy", "account", "binding", "model"]) @MainActor
    func invalidationDuringBinaryStagingDiscardsTheClaim(reason: String) async throws {
        let gate = ResourceAttachmentQuotaGate()
        let f = try await ResourceBrowserHarness.make(composer: true, binary: Data([1, 2, 3, 4]), quotaGate: gate)
        defer { gate.release(); f.cleanup() }
        let conversation = try #require(f.model.selectedConversation)
        f.model.availableModels = [.init(id: conversation.modelID, capabilities: .init(inputModalities: [.text, .image]))]
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        gate.arm()
        let task = Task { await f.model.attachMCPResource(f.session, index: 0) }
        try await waitForBrowser { gate.entered }
        switch reason {
        case "conversation": f.model.addConversation()
        case "content": f.session.refresh()
        case "close": f.model.releaseMCPResourceBrowser(f.session)
        case "policy": await f.model.setMCPPermissionMode(.never, serverIdentifier: "fixture")
        case "binding":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].agentBinding = .init(accountID: "local", agentID: UUID())
            f.model.conversations[i].agentBinding = conversation.agentBinding
        case "model":
            let i = try #require(f.model.conversations.firstIndex(where: { $0.id == conversation.id }))
            f.model.conversations[i].modelID = "different-model"
            f.model.conversations[i].modelID = conversation.modelID
        default: await f.model.cancelAutoReviewApprovals(nextAccountID: "other-test-account")
        }
        gate.release()
        #expect(!(await task.value))
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let owner = AttachmentDraftOwner(accountID: "local", conversationID: conversation.id)
        #expect(try await index.draftUploads(owner: owner).isEmpty)
        #expect(f.model.pendingAttachments.isEmpty)
        #expect(f.model.draft.isEmpty)
        if reason == "conversation" { f.model.selection = conversation.id }
        #expect(f.model.pendingAttachments.isEmpty)
    }
    @Test @MainActor func explicitResourceInsertionPersistsTheExactSourcedJSON() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        let id = try #require(f.model.selection)
        f.model.draft = "Existing draft"
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.model.draft == "Existing draft")
        #expect(f.model.insertMCPResourceJSON(f.session, index: 0))
        let json = String(f.model.draft.dropFirst("Existing draft\n\n".count))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["kind"] as? String == "mcp_resource")
        #expect(object["server"] as? String == "fixture")
        #expect(object["identifier"] as? String == "fixture://alpha")
        #expect((object["value"] as? [String: Any])?["text"] as? String == "Synthetic result for fixture://alpha")
        #expect(f.model.conversations.first(where: { $0.id == id })?.messages.isEmpty == true)
        let store = ComposerDraftStore(url: f.root.appending(path: "composer-drafts.json"))
        let expected = f.model.draft
        try await waitForBrowser { (try? await store.draft(for: id, accountID: "local")) == expected }
    }

    @Test @MainActor func insertionRejectsChangedConversationEvenAfterReturning() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        let original = try #require(f.model.selection)
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        f.model.addConversation()
        #expect(f.model.selection != original)
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        f.model.selection = original
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        #expect(f.model.draft.isEmpty)
    }

    @Test @MainActor func promptJSONKeepsRolesAndPolicyRevocationPreventsInsertion() async throws {
        let f = try await ResourceBrowserHarness.make(composer: true)
        defer { f.cleanup() }
        f.session.changeSection(.prompts); try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.setPromptArgument("example", for: "code")
        f.session.getSelectedPrompt()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.model.insertMCPPromptJSON(f.session))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(f.model.draft.utf8)) as? [String: Any])
        #expect(object["kind"] as? String == "mcp_prompt")
        let result = try #require(object["value"] as? [String: Any])
        let messages = try #require(result["messages"] as? [[String: Any]])
        #expect(messages.first?["role"] as? String == "user")
        #expect((messages.first?["content"] as? [String: Any])?["text"] as? String == "Review: example")
        #expect(messages.last?["role"] as? String == "assistant")
        #expect((messages.last?["content"] as? [String: Any])?["data"] as? String == "AQID")
        let prior = f.model.draft
        await f.model.setMCPPermissionMode(.never, serverIdentifier: "fixture")
        #expect(!f.model.insertMCPPromptJSON(f.session))
        #expect(f.model.draft == prior)
    }
    @Test @MainActor func selectedResourceAndFormStayInTheirOwnWindow() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.refresh()
        try await waitForBrowser { f.session.hasLoaded }
        #expect(await f.connection.listStarts == 1)
        let resource = try #require(f.session.resources.first)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        #expect(form.target == f.session.activeTarget)
        #expect(form.target.conversationIdentifier == f.session.id.uuidString)
        #expect(form.target.toolName == "resources/read")
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.session.contents.first?.text == "Synthetic result for fixture://alpha")
        #expect(!f.model.insertMCPResourceJSON(f.session, index: 0))
        #expect(await f.connection.readStarts == ["fixture://alpha"])
        #expect(await f.connection.replies == ["fixture://alpha"])
        #expect(f.model.selection?.uuidString != form.target.conversationIdentifier)
    }

    @Test @MainActor func emptyResourceIsReportedAsACompletedRead() async throws {
        let f = try await ResourceBrowserHarness.make(empty: true)
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.session.hasRead && f.session.contents.isEmpty)
    }

    @Test @MainActor func closingOrDenyingPolicyInvalidatesPendingForm() async throws {
        for denyPolicy in [false, true] {
            let f = try await ResourceBrowserHarness.make()
            defer { f.cleanup() }
            f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
            f.session.read(try #require(f.session.resources.first))
            try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
            let form = try #require(f.model.pendingMCPForms.first)
            if denyPolicy { await f.model.setMCPPermissionMode(.never, serverIdentifier: "fixture") }
            else { f.model.releaseMCPResourceBrowser(f.session) }
            try await waitForBrowser { f.model.pendingMCPForms.isEmpty }
            #expect(f.session.closed && f.session.contents.isEmpty && f.session.resources.isEmpty)
            f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
            try await Task.sleep(for: .milliseconds(30))
            #expect(await f.connection.replies.isEmpty)
        }
    }

    @Test @MainActor func closeBeforeListHandoffPreventsRequest() async throws {
        let gate = ResourceBrowserGate(), f = try await ResourceBrowserHarness.make(gate: gate)
        defer { f.cleanup(); Task { await gate.release() } }
        f.session.refresh()
        try await waitForBrowser { await gate.entered }
        f.model.releaseMCPResourceBrowser(f.session)
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await f.connection.listStarts == 0)
        #expect(f.session.resources.isEmpty && f.session.closed)
    }

    @Test @MainActor func switchingResourcesCannotSendTheOldFormAnswer() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        let alpha = try #require(f.session.resources.first), beta = try #require(f.session.resources.last)
        f.session.read(alpha)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let old = try #require(f.model.pendingMCPForms.first)
        f.session.read(beta)
        try await waitForBrowser { f.model.pendingMCPForms.contains { $0.target == f.session.activeTarget } }
        let current = try #require(f.model.pendingMCPForms.first { $0.target == f.session.activeTarget })
        #expect(old.id != current.id)
        f.model.resolveMCPForm(old, resolution: .submit(["approved": .bool(true)]))
        f.model.resolveMCPForm(current, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.session.contents.first?.uri == "fixture://beta")
        #expect(await f.connection.replies == ["fixture://beta"])
    }

    @Test @MainActor func concurrentWindowsKeepTheirFormsAndResultsSeparate() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        let definition = try #require(f.model.mcpAccountDefinitions.first), slot = try #require(definition.accounts.first)
        let second = try #require(f.model.makeMCPResourceBrowser(definition: definition, slot: slot))
        defer { f.model.releaseMCPResourceBrowser(second) }
        f.session.refresh(); second.refresh()
        try await waitForBrowser { f.session.hasLoaded && second.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        second.read(try #require(second.resources.first))
        try await waitForBrowser { f.model.pendingMCPForms.count == 2 }
        let firstForm = try #require(f.model.pendingMCPForms.first { $0.target == f.session.activeTarget })
        let secondForm = try #require(f.model.pendingMCPForms.first { $0.target == second.activeTarget })
        #expect(firstForm.id != secondForm.id && firstForm.target != secondForm.target)
        f.model.resolveMCPForm(firstForm, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(second.loading && second.contents.isEmpty)
        f.model.releaseMCPResourceBrowser(f.session)
        #expect(f.model.pendingMCPForms.contains { $0.id == secondForm.id })
        f.model.resolveMCPForm(secondForm, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !second.loading }
        #expect(second.contents.first?.text == "Synthetic result for fixture://alpha")
        #expect(await f.connection.replies.count == 2)
    }

    @Test @MainActor func templateExpandsListsShowsURIAndReadsTheChosenResource() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        f.session.selectTemplate(try #require(f.session.templates.first))
        #expect(f.session.templateVariables == ["name", "format", "tags"])
        f.session.setTemplateField("name", value: "alice/bob")
        f.session.setTemplateField("format", value: "text/plain")
        f.session.setTemplateField("tags", kind: .list)
        #expect(f.session.expandedTemplateURI == nil && f.session.templateError != nil)
        f.session.setTemplateField("tags", value: #"["a","b/c"]"#)
        let uri = "fixture://docs/alice%2Fbob?format=text%2Fplain&tags=a&tags=b%2Fc"
        #expect(f.session.expandedTemplateURI == uri)
        f.session.readTemplate()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        #expect(form.target.toolName == "resources/read")
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(await f.connection.readStarts == [uri])
        #expect(f.session.contents.first?.uri == uri)
        f.session.setTemplateField("name", value: "changed")
        #expect(f.session.contents.isEmpty && !f.session.hasRead)
    }

    @Test @MainActor func unsupportedCompletionsAreUnavailableForBothBrowsers() async throws {
        let f = try await ResourceBrowserHarness.make(completionSupported: false)
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        #expect(!f.session.completionAvailable)
        f.session.selectTemplate(try #require(f.session.templates.first))
        f.session.requestTemplateSuggestions(for: "name")
        #expect(!f.session.loading)
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        #expect(!f.session.completionAvailable)
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.requestSuggestions(for: "code")
        #expect(!f.session.loading && f.session.completionResult == nil)
        #expect(await f.connection.completionCalls.isEmpty)
    }

    @Test @MainActor func templateSuggestionsUseOnlyIncludedTextContext() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        f.session.selectTemplate(try #require(f.session.templates.first))
        f.session.setTemplateField("name", value: "Swi")
        f.session.setTemplateField("format", value: "json")
        f.session.setTemplateField("tags", kind: .list)
        f.session.setTemplateField("tags", value: #"["private"]"#)
        #expect(await f.connection.completionCalls.isEmpty)
        f.session.requestTemplateSuggestions(for: "name")
        try await waitForBrowser { f.session.completionResult != nil }
        #expect(await f.connection.completionReferences == [.resource("fixture://docs/{name}{?format,tags*}")])
        #expect(await f.connection.completionCalls == [.object(["name": .string("name"), "value": .string("Swi"),
            "context": .object(["format": .string("json")])])])
        f.session.useTemplateSuggestion("SwiftUI", for: "name")
        #expect(f.session.templateFields["name"]?.value == "SwiftUI")
        #expect(f.session.expandedTemplateURI == "fixture://docs/SwiftUI?format=json&tags=private")
        #expect(f.session.completionResult == nil)
    }

    @Test @MainActor func closingBeforeTemplateListHandoffPreventsRequest() async throws {
        let gate = ResourceBrowserGate(), f = try await ResourceBrowserHarness.make(gate: gate)
        defer { f.cleanup(); Task { await gate.release() } }
        f.session.changeSection(.templates)
        try await waitForBrowser { await gate.entered }
        f.model.releaseMCPResourceBrowser(f.session)
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await f.connection.templateListStarts == 0)
        #expect(f.session.templates.isEmpty && f.session.closed)
    }

    @Test @MainActor func templateMapAndExcludedValuesUpdatePreviewWithoutSending() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        f.session.selectTemplate(try #require(f.session.templates.first))
        f.session.setTemplateField("name", value: "report")
        f.session.setTemplateField("format", included: false)
        f.session.setTemplateField("tags", kind: .map)
        f.session.setTemplateField("tags", value: #"{"x":"a/b","empty":""}"#)
        #expect(f.session.expandedTemplateURI == "fixture://docs/report?empty=&x=a%2Fb")
        #expect(await f.connection.readStarts.isEmpty)
        f.session.selectTemplate(try #require(f.session.templates.last))
        #expect(f.session.expandedTemplateURI == nil && f.session.templateError != nil)
        f.session.readTemplate()
        #expect(await f.connection.readStarts.isEmpty)
    }

    @Test @MainActor func closingTemplateWindowRevokesPendingReadForm() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        f.session.selectTemplate(try #require(f.session.templates.first))
        f.session.setTemplateField("name", value: "example")
        f.session.readTemplate()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        f.model.releaseMCPResourceBrowser(f.session)
        try await waitForBrowser { f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await f.connection.replies.isEmpty)
        #expect(f.session.contents.isEmpty && f.session.closed)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"]) @MainActor func templateWindowRenders(language: String) async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.templates)
        try await waitForBrowser { f.session.templatesLoaded }
        f.session.selectTemplate(try #require(f.session.templates.first))
        f.session.setTemplateField("name", value: "example")
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 620, height: 740)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 740), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: image).perform([recognition])
            let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            #expect(text.contains("Document template")); #expect(text.contains("example"))
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-template-\(language).png"))
            }
        }
    }

    @Test @MainActor func selectedPromptKeepsItsFormAndResultInWindow() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        #expect(await f.connection.promptStarts.isEmpty)
        f.session.setPromptArgument("let value = 1", for: "code")
        f.session.getSelectedPrompt()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        #expect(form.target.toolName == "prompts/get")
        #expect(form.target.conversationIdentifier == f.session.id.uuidString)
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(await f.connection.promptStarts == [["code": "let value = 1"]])
        #expect(f.session.promptResult?.messages.first?.content.objectValue?["text"] == .string("Review: let value = 1"))
        #expect(f.model.selection?.uuidString != form.target.conversationIdentifier)
        f.session.setPromptArgument("changed", for: "code")
        #expect(f.session.promptResult == nil)
    }

    @Test @MainActor func requiredPromptArgumentMayBeAnEmptyString() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.getSelectedPrompt()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        #expect(await f.connection.promptStarts == [["code": ""]])
        let form = try #require(f.model.pendingMCPForms.first)
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { !f.session.loading }
        #expect(f.session.promptResult?.messages.first?.content.objectValue?["text"] == .string("Review: "))
    }

    @Test @MainActor func suggestionsAreExplicitAndApplyOnlyToTheSelectedArgument() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.setPromptArgument("source example", for: "code")
        f.session.setPromptArgument("Swi", for: "language")
        #expect(await f.connection.completionCalls.isEmpty)
        f.session.requestSuggestions(for: "language")
        try await waitForBrowser { !f.session.loading && f.session.completionResult != nil }
        #expect(await f.connection.completionCalls == [.object(["name": .string("language"), "value": .string("Swi"),
            "context": .object(["code": .string("source example")])])])
        #expect(f.session.completionResult?.hasMore == true)
        f.session.useSuggestion("not returned", for: "language")
        #expect(f.session.promptArguments["language"] == "Swi")
        f.session.useSuggestion("SwiftUI", for: "language")
        #expect(f.session.promptArguments["language"] == "SwiftUI")
        #expect(f.session.promptArguments["code"] == "source example")
        #expect(f.session.completionResult == nil)
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func completionSuggestionsRender(language: String) async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.setPromptArgument("Swi", for: "code")
        f.session.requestSuggestions(for: "code")
        try await waitForBrowser { f.session.completionResult != nil }
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 700)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: image).perform([recognition])
            let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            #expect(text.contains("Swift"))
            #expect(f.session.completionResult?.values == ["Swift", "SwiftUI"])
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "completion-browser-\(language).png"))
            }
        }
    }

    @Test @MainActor func closingBeforeCompletionHandoffPreventsRequest() async throws {
        let gate = ResourceBrowserGate(), f = try await ResourceBrowserHarness.make(gate: gate)
        defer { f.cleanup(); Task { await gate.release() } }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.setPromptArgument("private", for: "code")
        f.session.requestSuggestions(for: "code")
        try await waitForBrowser { await gate.entered }
        f.model.releaseMCPResourceBrowser(f.session)
        await gate.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(await f.connection.completionCalls.isEmpty)
        #expect(f.session.completionResult == nil && f.session.closed)
    }

    @Test @MainActor func closingPromptWindowRevokesPendingForm() async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        f.session.setPromptArgument("example", for: "code")
        f.session.getSelectedPrompt()
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        let form = try #require(f.model.pendingMCPForms.first)
        f.model.releaseMCPResourceBrowser(f.session)
        try await waitForBrowser { f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
        try await Task.sleep(for: .milliseconds(30))
        #expect(await f.connection.promptReplies == 0)
        #expect(f.session.promptResult == nil && f.session.prompts.isEmpty)
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func promptWindowRenders(language: String) async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.changeSection(.prompts)
        try await waitForBrowser { f.session.promptsLoaded }
        f.session.selectPrompt(try #require(f.session.prompts.first))
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 620)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            #expect(image.width >= 720 && image.height >= 620)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Server prompts")); #expect(text.contains("Review code")); #expect(text.contains("Get prompt"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "prompt-browser-\(language).png"))
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func resourceWindowRenders(language: String) async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 520)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            #expect(image.width >= 720 && image.height >= 520)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Server resources")); #expect(text.contains("Alpha"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-browser-\(language).png"))
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func changedResourceNoticeRenders(language: String) async throws {
        let f = try await ResourceBrowserHarness.make()
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        let resource = try #require(f.session.resources.first)
        f.session.read(resource)
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { f.session.hasRead }
        try f.connection.changes.resourceUpdated(uri: resource.uri)
        try await waitForBrowser { f.session.resourceChanged }
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 720, height: 520)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("This resource may have changed"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-changed-\(language).png"))
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func incompleteResourceMonitoringNoticeRenders(language: String) async throws {
        let result = MCPResourceResult(contents: [.init(type: "text", text: "snapshot", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(resourceResults: [result], unwatchableURIs: ["fixture://child"])
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first)); try await completeResourceRead(f)
        #expect(f.session.resourceMonitoringIncomplete)
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 620, height: 520)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Some resource changes cannot be monitored"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-monitoring-incomplete-\(language).png"))
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant"]) @MainActor func resourceRecheckProgressRenders(language: String) async throws {
        let gate = ResourceBrowserGate()
        let result = MCPResourceResult(contents: [.init(type: "text", text: "snapshot", uri: "fixture://child")])
        let f = try await ResourceBrowserHarness.make(resourceResults: [result], watchGate: gate, watchGateURI: "fixture://child")
        defer { Task { await gate.release() }; f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        f.model.resolveMCPForm(try #require(f.model.pendingMCPForms.first), resolution: .submit(["approved": .bool(true)]))
        try await waitForBrowser { await gate.entered }
        #expect(f.session.checkingResourceChanges)
        try await withUIAsyncRenderTurn(language: language) {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: language)).frame(width: 620, height: 520)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            if language == "en" {
                let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
                try VNImageRequestHandler(cgImage: image).perform([recognition])
                let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
                #expect(text.contains("Checking returned resources for changes"))
            }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-recheck-progress-\(language).png"))
            }
        }
    }

    @Test(arguments: ["form", "content", "empty"]) @MainActor func selectedResourceStatesRender(state: String) async throws {
        let f = try await ResourceBrowserHarness.make(empty: state == "empty")
        defer { f.cleanup() }
        f.session.refresh(); try await waitForBrowser { f.session.hasLoaded }
        f.session.read(try #require(f.session.resources.first))
        try await waitForBrowser { !f.model.pendingMCPForms.isEmpty }
        if state != "form" {
            let form = try #require(f.model.pendingMCPForms.first)
            f.model.resolveMCPForm(form, resolution: .submit(["approved": .bool(true)]))
            try await waitForBrowser { !f.session.loading }
        }
        try await withUIAsyncRenderTurn(language: "en") {
            let content = MCPResourceBrowserView(session: f.session).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: "en")).frame(width: 720, height: 620)
                .background(Color.white).preferredColorScheme(.light)
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(120))
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = try #require(bitmap.cgImage)
            let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
            try VNImageRequestHandler(cgImage: image).perform([recognition])
            let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
            #expect(text.contains("fixture://alpha"))
            if state == "form" { #expect(text.contains("Confirm read")); #expect(text.contains("Send answer")) }
            else if state == "empty" { #expect(text.contains("This resource returned no content")) }
            else { #expect(text.contains("Synthetic result")); #expect(text.contains("Copy")) }
            if let directory = ProcessInfo.processInfo.environment["FILICON_RESOURCE_BROWSER_PREVIEW_DIRECTORY"] {
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: directory).appending(path: "resource-browser-\(state).png"))
            }
        }
    }
}
