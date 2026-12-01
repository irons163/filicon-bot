import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconAutomations
import FiliconChannels
import FiliconDomain

private struct PersonaWorkflowExecutor: AgentWorkflowStepExecutor {
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        Issue.record("Saving a workflow must not run it")
        return "unexpected"
    }
}

private struct UnrelatedFence: SynchronousExecutionFence {
    func check() throws { }
    func commit<Value>(_ operation: () throws -> Value) throws -> Value { try operation() }
    func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence { self }
}

private struct PersonaOfflineConnector: ChannelConnector {
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Offline fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { .init { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("This test must not send")
    }
}

private final class ObservedFence: SynchronousExecutionFence, @unchecked Sendable {
    private let lock = NSLock()
    private let lease: AgentWorkflowExecutionScope.Lease
    private var inside = false
    private var unsafeInvalidation = false
    init(_ lease: AgentWorkflowExecutionScope.Lease) { self.lease = lease }
    func check() throws { try lease.check() }
    func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence { throw CancellationError() }
    func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        lock.withLock { inside = true }
        defer { lock.withLock { inside = false } }
        return try lease.commit(operation)
    }
    func invalidate(_ scope: AgentWorkflowExecutionScope) {
        let wouldDeadlock = lock.withLock { if inside { unsafeInvalidation = true }; return inside }
        if !wouldDeadlock { scope.invalidate() }
    }
    var invalidatedInsideCommit: Bool { lock.withLock { unsafeInvalidation } }
}

@Suite("Management commits retain their turn identity", .timeLimit(.minutes(1)))
struct AgentManagementCommitPersonaTests {
    @Test func disconnectInvalidatesInboundScopeAfterLeavingCommitFence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-disconnect-scope-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let ownerID = UUID()
        let connection = ChannelConnection(connectorID: "slack", displayName: "Own",
            secretReference: "keychain://channels/test-only", agentID: ownerID)
        try await channels.saveConnection(connection)
        await channels.register(PersonaOfflineConnector())
        let envelope = ChannelEnvelope(connectionID: connection.id, externalEventID: "event",
            address: .init(platform: "slack", channelID: "fixture"), senderID: "sender", senderDisplayName: "Sender",
            text: "Disconnect", timestamp: Date())
        #expect(try await channels.ingest(envelope))
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        let fence = ObservedFence(lease)
        let admission = try await channels.prepareInbound(envelope, accountID: "local", invalidate: { fence.invalidate(scope) })
        let change = try await channels.proposeDisconnection(agentID: ownerID, platform: "slack")
        let lifetime = ChannelDisconnectionLifetime(executionFence: fence)
        try await channels.applyDisconnection(change, lifetime: lifetime)
        #expect(!fence.invalidatedInsideCommit)
        #expect(!lease.isActive && !admission.isActive)
        #expect(lifetime.committed(change))
        #expect(await channels.connections().isEmpty)
    }

    @Test(arguments: ["valid", "peer-invalidated", "incompatible"])
    func nestedFencesCombineOrFailClosed(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-management-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "agents.json")
        let agents = try AgentService(storeURL: file)
        let owner = try await agents.create(name: "Owner")
        let peer = try await agents.create(name: "Peer")
        let ownerLease = try await agents.captureDirectTurnIdentity(owner)
        let peerLease = try await agents.captureDirectTurnIdentity(peer)
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Own",
            secretReference: "keychain://channels/test-only", enabled: false, agentID: owner.id)
        try await channels.saveConnection(connection)
        let change = try await channels.proposeDisconnection(agentID: owner.id, platform: "slack")
        let parent = ChannelDisconnectionLifetime(executionFence: ownerLease)
        let fence: any SynchronousExecutionFence = mode == "incompatible" ? UnrelatedFence() : peerLease
        let lifetime = ChannelDisconnectionLifetime(parent: parent, executionFence: fence)
        if mode == "peer-invalidated" {
            let other = try AgentService(storeURL: file)
            var changed = peer; changed.instructions = "Changed"
            try await other.update(changed); try await other.update(peer)
        }
        if mode == "valid" { try await channels.applyDisconnection(change, lifetime: lifetime) }
        else { await #expect(throws: CancellationError.self) { try await channels.applyDisconnection(change, lifetime: lifetime) } }
        #expect(await channels.connections().isEmpty == (mode == "valid"))
        #expect(lifetime.committed(change) == (mode == "valid"))
    }

    @Test(arguments: ["workflow-write", "workflow-delete", "routine", "channel"], ["approval-owner", "approval-peer", "approval-unrelated", "commit-owner", "commit-peer", "commit-unrelated"])
    func managementCommitRetainsTurn(target: String, scenario: String) async throws {
        let phase = scenario.hasPrefix("approval-") ? "approval" : "commit"
        let mode = String(scenario.split(separator: "-").last!)
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-management-persona-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agentFile = root.appending(path: "agents.json")
        let agents = try AgentService(storeURL: agentFile)
        let owner = try await agents.create(name: "Owner")
        let peer = try await agents.create(name: "Peer")
        let ownerLease = try await agents.captureDirectTurnIdentity(owner)
        let peerLease = try await agents.captureDirectTurnIdentity(peer)
        let lease = try ownerLease.inheriting(peerLease)
        let other = try AgentService(storeURL: agentFile)
        let workflowFile = root.appending(path: "workflows.json")
        let workflows = try WorkflowService(store: AgentWorkflowStore(persistenceURL: workflowFile),
            runtime: AgentWorkflowRuntime(executor: PersonaWorkflowExecutor()))
        let workflow = try await workflows.create(.init(id: "existing", agentID: owner.id, name: "Existing", steps: [.prompt("Original")]))
        let routineFile = root.appending(path: "automations.json")
        let automations = try AutomationService(storeURL: routineFile)
        let routine = try await automations.save(.init(agentID: owner.id, name: "Routine", prompt: "Review",
            trigger: .cron(expression: "@daily", timeZoneIdentifier: "UTC")))
        let channelFile = root.appending(path: "channels.json")
        let channels = try ChannelService(storeURL: channelFile)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Own",
            secretReference: "keychain://channels/test-only", enabled: false, agentID: owner.id)
        try await channels.saveConnection(connection)
        let changePersona: @Sendable () async throws -> Void = {
            if mode == "unrelated" { _ = try await agents.create(name: "Unrelated") }
            else {
                let original = mode == "owner" ? owner : peer
                var changed = original; changed.instructions = "Temporary external change"
                try await other.update(changed); try await other.update(original)
                do { _ = try await agents.create(name: "Conflicting writer"); Issue.record("Expected stale write") }
                catch { }
            }
        }
        let origin = UUID()
        let session = AgentManagementSession(originID: origin, agents: agents, automations: automations,
            authorizeRoutine: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitRoutine: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                return try await automations.applyStateChange(change, lifetime: lifetime)
            }, workflows: workflows,
            authorizeWorkflow: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitWorkflow: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                return try await workflows.applyAgentWrite(change, lifetime: lifetime)
            }, authorizeWorkflowDeletion: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitWorkflowDeletion: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                try await workflows.applyAgentDeletion(change, lifetime: lifetime)
            }, channels: channels,
            authorizeChannel: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitChannel: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                try await channels.applyDisconnection(change, lifetime: lifetime)
            })
        let fields: [String: String]
        switch target {
        case "workflow-write": fields = ["target": "workflow", "action": "write", "name": "New workflow", "description": "Test", "body": "Review"]
        case "workflow-delete": fields = ["target": "workflow", "action": "delete", "id": workflow.id]
        case "routine": fields = ["target": "routine", "action": "pause", "id": routine.id.uuidString]
        default: fields = ["target": "channel", "action": "disconnect", "platform": "slack"]
        }
        let call = try NormalizedToolCall(id: "management", name: "update_state", argumentsJSON: JSONEncoder().encode(fields))
        let tool = session.tools(for: owner.id, executionLease: lease)[2]
        if mode == "unrelated" { _ = try await tool.execute(call, context: .init(conversationID: origin)) }
        else { await #expect(throws: (any Error).self) { _ = try await tool.execute(call, context: .init(conversationID: origin)) } }
        switch target {
        case "workflow-write":
            let reopened = try AgentWorkflowStore(persistenceURL: workflowFile)
            #expect((await reopened.list().count == 2) == (mode == "unrelated"))
        case "workflow-delete":
            let reopened = try AgentWorkflowStore(persistenceURL: workflowFile)
            #expect((await reopened.get(workflow.id) == nil) == (mode == "unrelated"))
        case "routine":
            let reopened = try AutomationService(storeURL: routineFile)
            #expect((await reopened.list(agentID: owner.id).first?.enabled == false) == (mode == "unrelated"))
        default:
            let reopened = try ChannelService(storeURL: channelFile)
            #expect((await reopened.connections().isEmpty) == (mode == "unrelated"))
        }
    }
}
