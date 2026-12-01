import Foundation
import Testing
import FiliconAgents
import FiliconDomain
import FiliconProviderKit
import FiliconAppServices
import FiliconMCP
@testable import Filicon

private actor GroupOutcomeGate {
    private(set) var started = false
    private(set) var cancelled = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func begin() { started = true }
    func waitAfterCancellation() async {
        cancelled = true
        if released { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private struct GroupOutcomeTool: ToolExecutor {
    let descriptor = ToolDescriptor(name: "synthetic-remote", inputSchema: Data(#"{"type":"object"}"#.utf8))
    let gate: GroupOutcomeGate
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        await gate.begin()
        do { try await Task.sleep(for: .seconds(60)) }
        catch { await gate.waitAfterCancellation(); throw ToolRemoteOutcomeUnknown() }
        throw CancellationError()
    }
}

private struct GroupOutcomeProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "group-outcome-fixture", displayName: "Synthetic", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "synthetic")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { continuation in
            do {
                let call = try NormalizedToolCall(id: "remote-task", name: "synthetic-remote", argumentsJSON: Data("{}".utf8))
                continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                continuation.yield(.toolCallArgumentsDelta(id: call.id, delta: "{}"))
                continuation.yield(.toolCallCompleted(call))
                continuation.yield(.completed(.toolUse))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
}

private struct DelegatedGroupOutcomeProvider: AIProvider {
    let destinationID: UUID
    let descriptor = ProviderDescriptor(id: "group-delegated-outcome", displayName: "Synthetic", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "synthetic")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { continuation in
            do {
                if !request.toolExchanges.isEmpty {
                    continuation.yield(.textDelta("PASS")); continuation.yield(.completed(.stop))
                } else {
                    let target = request.messages.first?.text.contains("Your name is Destination member,") == true
                    let name: ToolName = target ? "synthetic-remote" : "SendToAgent"
                    let arguments = target ? Data("{}".utf8) : try JSONEncoder().encode([
                        "recipientID": destinationID.uuidString, "message": "Run the synthetic remote task"
                    ])
                    let call = try NormalizedToolCall(id: target ? "remote" : "handoff", name: name, argumentsJSON: arguments)
                    continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                    continuation.yield(.toolCallCompleted(call)); continuation.yield(.completed(.toolUse))
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }
}

@MainActor private func waitForGroupOutcome(_ stage: String, _ predicate: () async -> Bool) async throws {
    for _ in 0..<1_000 {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw ProviderError.transport("Synthetic group fixture timed out at \(stage)")
}

@Test(.timeLimit(.minutes(1)), arguments: ["stop", "caller-cancel", "storage", "account", "members", "members-aba"]) @MainActor
func stoppingGroupShowsUnknownRemoteOutcomeInTheApp(mode: String) async throws {
    let root = TestScratch.directory.appending(path: "filicon-group-outcome-app-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
    let agent = try await agents.create(name: "Synthetic member", providerID: "group-outcome-fixture", modelID: "synthetic")
    let replacement = try await agents.create(name: "Synthetic replacement", providerID: "group-outcome-fixture", modelID: "synthetic")
    let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
    let group = try await groups.create(name: "Synthetic group", memberIDs: [agent.id])
    let credentials = KeychainCredentialStore(service: "com.filicon.synthetic-group.\(UUID().uuidString)")
    let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
    await model.registry.register(GroupOutcomeProvider())
    await model.bootstrap()
    await model.setAutomationRuntimeActive(false)
    model.setWorkflowRuntimeActive(false)
    let gate = GroupOutcomeGate()
    await model.toolCatalog.register(GroupOutcomeTool(gate: gate))
    let send = Task { await model.sendGroupMessage(groupID: group.id, text: "Synthetic group request") }
    defer { send.cancel(); Task { await gate.release() } }
    try await waitForGroupOutcome("tool start") { await gate.started }
    let stop = Task { await model.stopGroup(id: group.id) }
    if mode == "caller-cancel" { send.cancel() }
    try await waitForGroupOutcome("tool cancellation") { await gate.cancelled }
    await stop.value
    if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "synthetic-next-account") }
    if mode == "members" || mode == "members-aba" {
        await model.updateGroupMembers(groupID: group.id, memberIDs: [replacement.id])
    }
    if mode == "members-aba" { await model.updateGroupMembers(groupID: group.id, memberIDs: [agent.id]) }
    if mode == "storage" {
        let store = root.appending(path: "groups.json")
        try FileManager.default.moveItem(at: store, to: root.appending(path: "groups-backup.json"))
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false)
    }
    await gate.release()
    await send.value
    let notice = FiliconLocalization.message(ToolRemoteOutcomeUnknown().localizedDescription)
    if mode == "stop" || mode == "caller-cancel" || mode == "storage" { #expect(model.errorMessage?.contains(notice) == true) }
    else { #expect(model.errorMessage?.contains(notice) != true) }
    if mode == "storage" {
        #expect(model.errorMessage?.contains(FiliconLocalization.message("The final conversation state was not saved.")) == true)
    }
}

@Test(.timeLimit(.minutes(1))) @MainActor
func stoppingGroupMCPTaskShowsUnknownRemoteOutcomeInTheApp() async throws {
    let root = TestScratch.directory.appending(path: "filicon-group-mcp-stop-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
    let agent = try await agents.create(name: "Synthetic member", providerID: "group-mcp-fixture", modelID: "synthetic")
    let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
    let group = try await groups.create(name: "Synthetic group", memberIDs: [agent.id])
    let credentials = KeychainCredentialStore(service: "com.filicon.synthetic-group-mcp.\(UUID().uuidString)")
    let probe = StopFixtureProbe()
    let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                         credentialStoreOverride: credentials, mcpConnectionFactoryOverride: StopFixtureFactory(probe: probe))
    await model.registry.register(StopFixtureProvider(descriptor: .init(id: "group-mcp-fixture", displayName: "Synthetic", requiresAPIKey: false), modelID: "synthetic"))
    await model.bootstrap()
    await model.setAutomationRuntimeActive(false)
    model.setWorkflowRuntimeActive(false)
    await model.addMCPHTTPServer(identifier: "fixture", displayName: "Synthetic", endpoint: "https://fixture.example/mcp")
    await model.refreshMCP()
    try await waitForGroupOutcome("catalog") { model.mcpCatalog.tools.contains { $0.name == "remote" } }
    let send = Task { await model.sendGroupMessage(groupID: group.id, text: "Synthetic group request") }
    defer { send.cancel() }
    try await waitForGroupOutcome("group start") { model.runningGroups.contains(group.id) }
    try await waitForGroupOutcome("approval") { !model.pendingAutoReviewApprovals.isEmpty || !model.runningGroups.contains(group.id) }
    if model.pendingAutoReviewApprovals.isEmpty {
        Issue.record("Synthetic group stopped before approval: \(model.errorMessage ?? "none"); methods: \(await probe.methods)")
    }
    let approval = try #require(model.pendingAutoReviewApprovals.first)
    await model.resolveGroupApproval(approval, groupID: group.id, approve: true)
    try await waitForGroupOutcome("remote task") {
        if let request = model.pendingMCPApprovals.first { model.resolveMCPApproval(request, resolution: .allowOnce) }
        return await probe.started || !model.runningGroups.contains(group.id)
    }
    #expect(await probe.started)
    await model.stopGroup(id: group.id)
    await send.value
    let notice = FiliconLocalization.message(ToolRemoteOutcomeUnknown().localizedDescription)
    #expect(model.errorMessage?.contains(notice) == true)
    let methods = await probe.methods
    #expect(methods.contains("tools/call") && methods.contains("tasks/get"))
    #expect(methods.filter { $0 == "tasks/cancel" }.count <= 1)
}

@Test(.timeLimit(.minutes(1)), arguments: ["stop", "account", "members", "members-aba", "storage"]) @MainActor
func delegatedDestinationShowsUnknownRemoteOutcomeAfterStop(mode: String) async throws {
    let root = TestScratch.directory.appending(path: "filicon-delegated-outcome-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let credentials = KeychainCredentialStore(service: "com.filicon.synthetic-delegated.\(UUID().uuidString)")
    let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
    await model.bootstrap()
    await model.setAutomationRuntimeActive(false)
    model.setWorkflowRuntimeActive(false)
    let sender = try #require(await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "group-delegated-outcome", modelID: "synthetic"))
    let member = try #require(await model.createAgent(name: "Destination member", summary: "", instructions: "", providerID: "group-delegated-outcome", modelID: "synthetic"))
    #expect(await model.createGroup(name: "Origin", summary: "", memberIDs: [sender.id]))
    #expect(await model.createGroup(name: "Destination", summary: "", memberIDs: [sender.id, member.id]))
    let origin = try #require(model.groups.first(where: { $0.name == "Origin" }))
    let destination = try #require(model.groups.first(where: { $0.name == "Destination" }))
    await model.registry.register(DelegatedGroupOutcomeProvider(destinationID: destination.id))
    let gate = GroupOutcomeGate()
    defer { Task { await gate.release() } }
    await model.toolCatalog.register(GroupOutcomeTool(gate: gate))
    let send = Task { await model.sendGroupMessage(groupID: origin.id, text: "Delegate the remote task") }
    defer { send.cancel() }
    try await waitForGroupOutcome("delegation approval") { !model.pendingAutoReviewApprovals.isEmpty }
    let approval = try #require(model.pendingAutoReviewApprovals.first)
    await model.resolveGroupApproval(approval, groupID: origin.id, approve: true)
    try await waitForGroupOutcome("remote start") { await gate.started }
    await model.stopGroup(id: destination.id)
    try await waitForGroupOutcome("remote cancellation") { await gate.cancelled }
    if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "synthetic-next-account") }
    if mode == "members" || mode == "members-aba" {
        await model.updateGroupMembers(groupID: destination.id, memberIDs: [sender.id])
    }
    if mode == "members-aba" {
        await model.updateGroupMembers(groupID: destination.id, memberIDs: [sender.id, member.id])
    }
    if mode == "storage" {
        let store = root.appending(path: "groups.json")
        try FileManager.default.moveItem(at: store, to: root.appending(path: "groups-backup.json"))
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false)
    }
    await gate.release()
    await send.value
    let warning = FiliconLocalization.message(ToolRemoteOutcomeUnknown().localizedDescription)
    #expect(model.groupMessages[destination.id, default: []].contains { $0.text.contains(warning) } == (mode == "stop"))
    if mode == "storage" {
        #expect(model.errorMessage?.contains(warning) == true)
        #expect(model.errorMessage?.contains(FiliconLocalization.message("The final conversation state was not saved.")) == true)
    } else {
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let restored = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let messages = await restored.messages(groupID: destination.id)
        #expect(messages.contains { $0.text.contains(warning) } == (mode == "stop"))
    }
}
