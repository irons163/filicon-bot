import Foundation
import Testing
@testable import Filicon
import FiliconDomain
import FiliconMCP

private actor AppApprovalConnection: MCPGuardedConnection {
    private(set) var calls: [(String, MCPJSONValue)] = []
    let tool: MCPToolDescriptor
    init(tool: MCPToolDescriptor) { self.tool = tool }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] { [tool] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult {
        calls.append((name, arguments))
        return .init(content: [.init(type: "text", text: "authorized")])
    }
    func callTool(name: String, arguments: MCPJSONValue, authority: MCPReplyAuthority,
                  serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPToolResult {
        try authority.commit { calls.append((name, arguments)) }
        return .init(content: [.init(type: "text", text: "authorized")])
    }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async {}
    func count() -> Int { calls.count }
}

private struct AppApprovalFactory: MCPConnectionFactory {
    let connection: AppApprovalConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private actor ApprovalPresentationBox {
    private var values: [MCPApprovalPresentation] = []
    func set(_ value: [MCPApprovalPresentation]) { values = value }
    func first() -> MCPApprovalPresentation? { values.first }
}

private final class ApprovalRevisionCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(UInt64, Int)] = []
    func append(_ revision: UInt64, count: Int) { lock.lock(); defer { lock.unlock() }; entries.append((revision, count)) }
    func snapshot() -> [(UInt64, Int)] { lock.lock(); defer { lock.unlock() }; return entries }
}

private func waitForApproval(_ box: ApprovalPresentationBox, excluding: UUID? = nil) async throws -> MCPApprovalPresentation {
    for _ in 0..<500 {
        if let value = await box.first(), value.id != excluding { return value }
        try await Task.sleep(for: .milliseconds(2))
    }
    throw MCPAuthorizationError.unknownRequest
}

private func appExecutor(
    annotations: MCPToolAnnotations,
    policy: MCPDispatchPolicy = .init(),
    box: ApprovalPresentationBox
) async throws -> (AuthorizedMCPToolExecutor, AppApprovalConnection, AppMCPApprovalBroker, MCPAuthorizationCoordinator) {
    let tool = MCPToolDescriptor(
        serverIdentifier: "mail-work", name: "send", description: "Send mail",
        inputSchema: .object([:]), annotations: annotations
    )
    let connection = AppApprovalConnection(tool: tool)
    let service = MCPService(factory: AppApprovalFactory(connection: connection))
    try await service.replaceConfigs([try MCPServerConfig(
        identifier: "mail-work", displayName: "Mail",
        transport: .stdio(executable: "/usr/bin/false", arguments: [], environmentReferences: [:], workingDirectory: nil)
    )])
    let catalog = await service.catalog()
    let version = try #require(catalog.configurationVersions["mail-work"])
    let authorization = MCPAuthorizationCoordinator()
    let broker = AppMCPApprovalBroker { values in Task { await box.set(values) } }
    return (
        AuthorizedMCPToolExecutor(
            dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: tool,
            accountIdentifier: "work", serverName: "Mail", accountName: "Work",
            policy: policy, expectedConfigurationVersion: version
        ),
        connection, broker, authorization
    )
}

@Suite("MCP authorization app integration")
struct MCPAuthorizationAppIntegrationTests {
    @Test func approvalReviewAndRiskReasonsAreLocalizedInAllSupportedLanguages() {
        let keys = ["Review all arguments below. Values under sensitive keys are hidden.",
                    "Malformed annotations", "Unknown annotation fields", "Read-only and destructive hints conflict",
                    "MCP tool arguments are too large or complex to review."]
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for key in keys {
                #expect((FiliconLocalization.string(key, language: language) == key) == (language == "en"), "\(language): \(key)")
            }
        }
    }
    @Test func approvalShowsAllNonSensitiveArgumentsWithoutTruncation() async throws {
        let box = ApprovalPresentationBox()
        let (executor, connection, broker, _) = try await appExecutor(
            annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true), box: box)
        let context = ToolContext(conversationID: UUID())
        let long = String(repeating: "x", count: 3_000) + "-visible-end"
        var fields: [String: MCPJSONValue] = [
            "a_text": .string(long), "items": .array((0..<35).map { .string("item-\($0)") }),
            "token": .string("fixture-secret-value"), "z_last": .string("last-field-visible")
        ]
        for index in 0..<35 { fields[String(format: "field-%02d", index)] = .string("value-\(index)") }
        let input: MCPJSONValue = .object(fields)
        let call = try NormalizedToolCall(id: "full-args", name: executor.descriptor.name, argumentsJSON: JSONEncoder().encode(input))
        let task = Task { try await executor.execute(call, context: context) }
        defer { task.cancel() }
        let approval = try await waitForApproval(box)
        #expect(approval.argumentsSummary.contains("-visible-end"))
        #expect(approval.argumentsSummary.contains("item-34"))
        #expect(approval.argumentsSummary.contains("last-field-visible"))
        #expect(approval.argumentsSummary.contains("<redacted>"))
        #expect(!approval.argumentsSummary.contains("fixture-secret-value"))
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        _ = try await task.value
        #expect(await connection.count() == 1)
    }

    @Test func fullArgumentReviewPreservesJSONValuesAndBoundsComplexity() throws {
        let value: MCPJSONValue = .object([
            "quote\"key": .string("Line one\nLine two \"quoted\" \\ slash 🌏"),
            "array": .array([.number(2.5), .bool(true), .null]),
            "direction\u{202E}key": .string("left\u{2066}right\u{2069}"),
            "nested": .object(["credential": .object(["value": .string("private")])])
        ])
        let rendered = try MCPArgumentsSummary.fullReview(value)
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(rendered.utf8))
        #expect(decoded == .object([
            "quote\"key": .string("Line one\nLine two \"quoted\" \\ slash 🌏"),
            "array": .array([.number(2.5), .bool(true), .null]),
            "direction\u{202E}key": .string("left\u{2066}right\u{2069}"),
            "nested": .object(["credential": .string("<redacted>")])
        ]))
        #expect(!rendered.contains("private"))
        #expect(!rendered.contains("\u{202E}"))
        #expect(!rendered.contains("\u{2066}"))
        #expect(rendered.contains("\\u202E"))
        var deep: MCPJSONValue = .null
        for _ in 0..<65 { deep = .array([deep]) }
        #expect(throws: AppMCPDispatchError.argumentsUnreviewable) { try MCPArgumentsSummary.fullReview(deep) }
        let many = MCPJSONValue.array(Array(repeating: .null, count: 100_000))
        #expect(throws: AppMCPDispatchError.argumentsUnreviewable) { try MCPArgumentsSummary.fullReview(many) }
    }

    @Test func oversizedArgumentsFailBeforeApprovalOrDispatch() async throws {
        let box = ApprovalPresentationBox()
        let (executor, connection, _, _) = try await appExecutor(
            annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true), box: box)
        let payload = MCPJSONValue.object(["body": .string(String(repeating: "x", count: MCPStdioTransport.maximumMessageBytes))])
        let call = try NormalizedToolCall(id: "oversized", name: executor.descriptor.name, argumentsJSON: JSONEncoder().encode(payload))
        await #expect(throws: AppMCPDispatchError.argumentsUnreviewable) { try await executor.execute(call, context: .init(conversationID: UUID())) }
        #expect(await box.first() == nil)
        #expect(await connection.count() == 0)
    }
    @Test func retiringCatalogPublishesOrderedApprovalRemoval() async throws {
        let capture = ApprovalRevisionCapture()
        let broker = AppMCPApprovalBroker(onFormsChange: { _, _ in }, onRevisionedChange: { revision, values in
            capture.append(revision, count: values.count)
        })
        let authorization = MCPAuthorizationCoordinator()
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "work",
            conversationIdentifier: UUID().uuidString, toolName: "send", arguments: .object([:]), configurationVersion: 5)
        let descriptor = MCPToolDescriptor(serverIdentifier: "mail", name: "send", description: nil,
                                           inputSchema: .object([:]), annotations: .init())
        guard case .approvalRequired(let request) = await authorization.prepare(target: target, descriptor: descriptor, policy: .init())
        else { Issue.record("Expected an approval request"); return }
        let ticket = await broker.ticket(serverIdentifier: "mail", accountIdentifier: "work", conversationIdentifier: target.conversationIdentifier)
        #expect(await broker.register(target, id: UUID(), fence: MCPReplyFence(), ticket: ticket))
        let presentation = MCPApprovalPresentation(request: request, serverName: "Mail", accountName: "Work", argumentsSummary: "{}", policy: .init())
        let task = Task { await broker.request(presentation) }
        defer { task.cancel() }
        for _ in 0..<300 {
            if !capture.snapshot().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await broker.retireCatalog(serverIdentifier: "mail", through: 5)
        guard case .cancelled = await task.value else { Issue.record("Old approval must be cancelled"); return }
        let entries = capture.snapshot()
        #expect(entries.map(\.0) == [1, 2])
        #expect(entries.map(\.1) == [1, 0])
    }
    @Test func rediscoveredCatalogDoesNotReuseOldPersistentApproval() async throws {
        let box = ApprovalPresentationBox()
        let tool = MCPToolDescriptor(serverIdentifier: "mail-work", name: "send", description: "Send mail",
            inputSchema: .object([:]), annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true))
        let connection = AppApprovalConnection(tool: tool)
        let service = MCPService(factory: AppApprovalFactory(connection: connection))
        try await service.replaceConfigs([try MCPServerConfig(identifier: "mail-work", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/false", arguments: [], environmentReferences: [:], workingDirectory: nil))])
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker { values in Task { await box.set(values) } }
        func executor(_ snapshot: MCPCatalogSnapshot) throws -> AuthorizedMCPToolExecutor {
            AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
                authorization: authorization, approvals: broker, tool: try #require(snapshot.tools.first), accountIdentifier: "work",
                serverName: "Mail", accountName: "Work", policy: .init(),
                expectedConfigurationVersion: try #require(snapshot.configurationVersions["mail-work"]))
        }
        let old = try executor(await service.catalog())
        let call = try NormalizedToolCall(id: "rediscovery", name: old.descriptor.name, argumentsJSON: Data("{}".utf8))
        let context = ToolContext(conversationID: UUID())
        let initial = Task { try await old.execute(call, context: context) }
        defer { initial.cancel() }
        let firstApproval = try await waitForApproval(box)
        #expect(await broker.resolveIfMatches(firstApproval, resolution: .allowAlways(scope: .tool)))
        #expect(try await initial.value.wireText == "authorized")
        await service.refresh()
        await #expect(throws: (any Error).self) { _ = try await old.execute(call, context: context) }
        #expect(await connection.count() == 1)
        let fresh = try executor(await service.catalog())
        let next = Task { try await fresh.execute(call, context: context) }
        defer { next.cancel() }
        let nextApproval = try await waitForApproval(box, excluding: firstApproval.id)
        #expect(await broker.resolveIfMatches(nextApproval, resolution: .allowOnce))
        #expect(try await next.value.wireText == "authorized")
        #expect(await connection.count() == 2)
    }

    @Test func configurationChangeWhileApprovalIsVisibleCannotDispatch() async throws {
        let box = ApprovalPresentationBox()
        let tool = MCPToolDescriptor(serverIdentifier: "mail-work", name: "send", description: "Send mail",
            inputSchema: .object([:]), annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true))
        let connection = AppApprovalConnection(tool: tool)
        let service = MCPService(factory: AppApprovalFactory(connection: connection))
        func config(_ path: String) throws -> MCPServerConfig {
            try MCPServerConfig(identifier: "mail-work", displayName: "Mail", transport: .streamableHTTP(
                url: URL(string: "https://example.test/\(path)")!, headerReferences: [:]))
        }
        try await service.replaceConfigs([config("old")])
        let catalog = await service.catalog()
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker { values in Task { await box.set(values) } }
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: try #require(catalog.tools.first), accountIdentifier: "work",
            serverName: "Mail", accountName: "Work", policy: .init(),
            expectedConfigurationVersion: try #require(catalog.configurationVersions["mail-work"]))
        let call = try NormalizedToolCall(id: "changed", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let context = ToolContext(conversationID: UUID())
        let task = Task { try await executor.execute(call, context: context) }
        defer { task.cancel() }
        let approval = try await waitForApproval(box)
        try await service.replaceConfigs([config("new")])
        #expect(await broker.resolveIfMatches(approval, resolution: .allowAlways(scope: .tool)))
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await connection.count() == 0)
        let newCatalog = await service.catalog()
        let newExecutor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: try #require(newCatalog.tools.first), accountIdentifier: "work",
            serverName: "Mail", accountName: "Work", policy: .init(),
            expectedConfigurationVersion: try #require(newCatalog.configurationVersions["mail-work"]))
        let freshCall = try NormalizedToolCall(id: "fresh", name: newExecutor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let fresh = Task { try await newExecutor.execute(freshCall, context: context) }
        defer { fresh.cancel() }
        let freshApproval = try await waitForApproval(box, excluding: approval.id)
        #expect(await broker.resolveIfMatches(freshApproval, resolution: .allowOnce))
        #expect(try await fresh.value.wireText == "authorized")
        #expect(await connection.count() == 1)
    }

    @Test func staleToolCatalogCannotDispatchToReplacedServer() async throws {
        let box = ApprovalPresentationBox()
        let tool = MCPToolDescriptor(serverIdentifier: "mail-work", name: "send", description: "Send mail",
            inputSchema: .object([:]), annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true))
        let connection = AppApprovalConnection(tool: tool)
        let service = MCPService(factory: AppApprovalFactory(connection: connection))
        func config(_ path: String) throws -> MCPServerConfig {
            try MCPServerConfig(identifier: "mail-work", displayName: "Mail", transport: .streamableHTTP(
                url: URL(string: "https://example.test/\(path)")!, headerReferences: [:]))
        }
        try await service.replaceConfigs([config("old")])
        let catalog = await service.catalog()
        let oldTool = try #require(catalog.tools.first)
        let authorization = MCPAuthorizationCoordinator()
        let broker = AppMCPApprovalBroker { values in Task { await box.set(values) } }
        let executor = AuthorizedMCPToolExecutor(dispatcher: MCPAuthorizedDispatcher(service: service, authorization: authorization),
            authorization: authorization, approvals: broker, tool: oldTool, accountIdentifier: "work",
            serverName: "Old Mail", accountName: "Work", policy: .init(),
            expectedConfigurationVersion: try #require(catalog.configurationVersions["mail-work"]))
        _ = await broker.cancelAll()
        try await service.replaceConfigs([config("new")])
        let call = try NormalizedToolCall(id: "stale", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        defer { task.cancel() }
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(await box.first() == nil)
        #expect(await connection.count() == 0)
    }

    @Test func allowDenyAndAlwaysExactStayBoundToOriginalContinuation() async throws {
        let box = ApprovalPresentationBox()
        let (executor, connection, broker, _) = try await appExecutor(
            annotations: .init(readOnlyHint: false, destructiveHint: false, openWorldHint: true), box: box
        )
        let context = ToolContext(conversationID: UUID())
        let first = try NormalizedToolCall(id: "deny", name: executor.descriptor.name, argumentsJSON: Data(#"{"to":"a","token":"secret"}"#.utf8))
        let denied = Task { try await executor.execute(first, context: context) }
        let deniedApproval = try await waitForApproval(box)
        #expect(deniedApproval.serverName == "Mail")
        #expect(deniedApproval.accountName == "Work")
        #expect(deniedApproval.request.risk.risk == .mutation)
        #expect(deniedApproval.argumentsSummary.contains("<redacted>"))
        #expect(await broker.resolveIfMatches(deniedApproval, resolution: .deny))
        await #expect(throws: MCPAuthorizationError.denied) { _ = try await denied.value }
        #expect(await connection.count() == 0)

        let approved = Task { try await executor.execute(first, context: context) }
        let once = try await waitForApproval(box, excluding: deniedApproval.id)
        #expect(await broker.resolveIfMatches(once, resolution: .allowAlways(scope: .exactArguments)))
        #expect(try await approved.value.wireText == "authorized")
        #expect(await connection.count() == 1)

        // Same exact arguments use the scoped grant; changed arguments must ask again.
        _ = try await executor.execute(first, context: context)
        #expect(await connection.count() == 2)
        let changed = try NormalizedToolCall(id: "changed", name: executor.descriptor.name, argumentsJSON: Data(#"{"to":"b"}"#.utf8))
        let pending = Task { try await executor.execute(changed, context: context) }
        let changedApproval = try await waitForApproval(box, excluding: once.id)
        let targets = await broker.cancel(conversationID: context.conversationID)
        #expect(targets.contains(changedApproval.request.target))
        await #expect(throws: MCPAuthorizationError.requestCancelled) { _ = try await pending.value }
    }

    @Test func unknownAnnotationsProjectReasonsAndManagedCeilingDisablesPersistentChoices() async throws {
        let box = ApprovalPresentationBox()
        let unknown = MCPToolAnnotations(
            readOnlyHint: true, destructiveHint: true, openWorldHint: false,
            hasUnknownFields: true
        )
        let (executor, _, broker, _) = try await appExecutor(
            annotations: unknown, policy: .init(userMode: .always, managedCeiling: .ask), box: box
        )
        let call = try NormalizedToolCall(id: "unknown", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: UUID())) }
        let approval = try await waitForApproval(box)
        #expect(approval.request.risk.risk == .unknown)
        #expect(!approval.request.risk.reasons.isEmpty)
        #expect(!approval.canPersist)
        #expect(!approval.canPersistTool)
        #expect(await broker.resolveIfMatches(approval, resolution: .allowOnce))
        _ = try await task.value
    }

    @Test func expiryAndGenerationCancellationNeverDispatch() async throws {
        let box = ApprovalPresentationBox()
        let (executor, connection, broker, authorization) = try await appExecutor(
            annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: true), box: box
        )
        let conversation = UUID()
        let call = try NormalizedToolCall(id: "cancel", name: executor.descriptor.name, argumentsJSON: Data("{}".utf8))
        let task = Task { try await executor.execute(call, context: .init(conversationID: conversation)) }
        let approval = try await waitForApproval(box)
        let targets = await broker.cancelAll()
        for target in targets {
            await authorization.advanceGeneration(
                serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                conversationIdentifier: target.conversationIdentifier
            )
        }
        await #expect(throws: MCPAuthorizationError.requestCancelled) { _ = try await task.value }
        #expect(await connection.count() == 0)
        #expect(targets.contains(approval.request.target))

        let expiredAuthorization = MCPAuthorizationCoordinator(now: { Date(timeIntervalSince1970: 0) })
        let expiredTarget = await expiredAuthorization.makeTarget(
            serverIdentifier: "mail-work", accountIdentifier: "work",
            conversationIdentifier: conversation.uuidString, toolName: "send", arguments: .object([:])
        )
        let expiredDescriptor = MCPToolDescriptor(
            serverIdentifier: "mail-work", name: "send", description: nil,
            inputSchema: .object([:]), annotations: .init()
        )
        guard case .approvalRequired(let expiredRequest) = await expiredAuthorization.prepare(
            target: expiredTarget, descriptor: expiredDescriptor, policy: .init()
        ) else { Issue.record("Expected an expiring approval"); return }
        let expiryBroker = AppMCPApprovalBroker()
        await expiryBroker.register(expiredRequest.target)
        let expiredDecision = await expiryBroker.request(.init(
            request: expiredRequest, serverName: "Mail", accountName: "Work",
            argumentsSummary: "{}", policy: .init()
        ))
        guard case .expired = expiredDecision else { Issue.record("Expired requests must not remain actionable"); return }

        // The app expiry cleanup cancels before resolving, so it removes the request without
        // ever minting an unused allow-once receipt—even if called before wall-clock expiry.
        let drainAuthorization = MCPAuthorizationCoordinator()
        let drainTarget = await drainAuthorization.makeTarget(
            serverIdentifier: "mail-work", accountIdentifier: "work",
            conversationIdentifier: "c-drain", toolName: "send", arguments: .object([:])
        )
        guard case .approvalRequired(let drainRequest) = await drainAuthorization.prepare(
            target: drainTarget, descriptor: expiredDescriptor, policy: .init()
        ) else { Issue.record("Expected a drainable request"); return }
        try await AuthorizedMCPToolExecutor.discardExpiredRequest(
            drainRequest.id, authorization: drainAuthorization, policy: .init()
        )
        await #expect(throws: MCPAuthorizationError.unknownRequest) {
            _ = try await drainAuthorization.resolve(
                requestID: drainRequest.id, resolution: .allowOnce, policy: .init()
            )
        }
    }

    @Test func userPolicyPersistenceContainsOnlyModeAndRawBypassIsAbsent() async throws {
        let root = TestScratch.directory.appending(path: "mcp-policy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "policy.json")
        let store = MCPUserPolicyStore(url: url)
        try await store.set(.never, serverIdentifier: "work")
        #expect(await store.mode(serverIdentifier: "work") == .never)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("work"))
        #expect(!text.localizedCaseInsensitiveContains("token"))
        #expect(!text.localizedCaseInsensitiveContains("managed"))

        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/Filicon/AppModel.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        #expect(!source.contains("private struct MCPToolExecutor"))
        #expect(!source.contains("service.callTool(server:"))
        #expect(source.contains("AuthorizedMCPToolExecutor"))
    }

    @Test func accountLogoutAndConfigFencesCancelOnlyMatchingContinuations() async throws {
        let broker = AppMCPApprovalBroker()
        func presentation(server: String, account: String, conversation: String) async throws -> MCPApprovalPresentation {
            let authorization = MCPAuthorizationCoordinator()
            let target = await authorization.makeTarget(
                serverIdentifier: server, accountIdentifier: account,
                conversationIdentifier: conversation, toolName: "send", arguments: .object([:])
            )
            let descriptor = MCPToolDescriptor(
                serverIdentifier: server, name: "send", description: nil,
                inputSchema: .object([:]), annotations: .init()
            )
            guard case .approvalRequired(let request) = await authorization.prepare(
                target: target, descriptor: descriptor, policy: .init()
            ) else { throw MCPAuthorizationError.denied }
            return .init(request: request, serverName: server, accountName: account,
                         argumentsSummary: "{}", policy: .init())
        }
        let work = try await presentation(server: "mail-work", account: "work", conversation: "c1")
        let personal = try await presentation(server: "mail-personal", account: "personal", conversation: "c1")
        await broker.register(work.request.target)
        await broker.register(personal.request.target)
        let workTask = Task { await broker.request(work) }
        let personalTask = Task { await broker.request(personal) }
        for _ in 0..<100 { await Task.yield() }

        let loggedOutTargets = await broker.cancel(serverIdentifier: "mail-work", accountIdentifier: "work")
        #expect(loggedOutTargets == [work.request.target])
        guard case .cancelled = await workTask.value else { Issue.record("Logout must cancel its exact account"); return }
        #expect(await broker.resolveIfMatches(personal, resolution: .allowOnce))
        guard case .resolution(.allowOnce) = await personalTask.value else { Issue.record("Other accounts must remain independently actionable"); return }

        await broker.register(work.request.target)
        let configTask = Task { await broker.request(work) }
        for _ in 0..<100 { await Task.yield() }
        #expect(await broker.cancelAll().contains(work.request.target))
        guard case .cancelled = await configTask.value else { Issue.record("Config replacement must cancel all generations"); return }

        // A target invalidated after prepare but before UI registration cannot reappear.
        await broker.register(personal.request.target)
        _ = await broker.cancelAll()
        guard case .cancelled = await broker.request(personal) else {
            Issue.record("A prepare-to-pending config race must fail closed"); return
        }
    }
}
