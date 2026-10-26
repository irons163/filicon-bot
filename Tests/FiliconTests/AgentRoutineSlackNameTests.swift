import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconAutomations
import FiliconChannels
import FiliconDomain

private actor RoutineDirectoryProbe {
    private(set) var reads = 0
    private(set) var changes: [AutomationStateChange] = []
    var values = [ChannelConversationInfo(id: "C123", name: "design"), .init(id: "C456", name: "engineering")]
    func read() -> [ChannelConversationInfo] { reads += 1; return values }
    func set(_ values: [ChannelConversationInfo]) { self.values = values }
    func record(_ change: AutomationStateChange) { changes.append(change) }
}
private struct RoutineDirectoryConnector: ChannelConnector {
    let probe: RoutineDirectoryProbe
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Routine fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { AsyncThrowingStream { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Routine proposal sent a channel message")
    }
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo] { await probe.read() }
}

@Suite("Approved Slack routine names", .serialized, .timeLimit(.minutes(1)))
struct AgentRoutineSlackNameTests {
    private struct Fixture {
        let root: URL
        let agents: AgentService
        let automations: AutomationService
        let channels: ChannelService
        let owner: AgentProfile
        let routine: Automation
        let connection: ChannelConnection
        let context = ToolContext(conversationID: UUID())
        let probe: RoutineDirectoryProbe
        func session(authorize: AgentManagementSession.RoutineAuthorizer? = nil,
                     commit: AgentManagementSession.RoutineCommitter? = nil) -> AgentManagementSession {
            .init(originID: context.conversationID, agents: agents,
                makeID: { UUID(uuidString: "A0000000-0000-0000-0000-000000000001")! },
                now: { Date(timeIntervalSince1970: 3_000) }, automations: automations,
                authorizeRoutine: authorize ?? { _, change, _, _ in await probe.record(change) },
                commitRoutine: commit, channels: channels)
        }
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "routine-slack-name-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try await agents.create(name: "Owner")
        let automations = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await automations.save(.init(agentID: owner.id, name: "Existing", prompt: "Existing task",
            trigger: .cron(expression: "@daily", timeZoneIdentifier: "UTC"), enabled: false,
            createdAt: Date(timeIntervalSince1970: 1_000)))
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json")), probe = RoutineDirectoryProbe()
        let connection = try await channels.saveConnection(.init(connectorID: "slack", displayName: "Owned workspace",
            accountLabel: "C123,C456", secretReference: "keychain://channels/fixture",
            agentID: owner.id, ownerAccountID: "local"))
        await channels.register(RoutineDirectoryConnector(probe: probe))
        return .init(root: root, agents: agents, automations: automations, channels: channels,
            owner: owner, routine: routine, connection: connection, probe: probe)
    }
    private func slack(_ channel: String, bySelf: Bool = false) -> [String: Any] {
        ["type": "slack", "channel": channel, "match": ["kind": "reaction", "emoji": ["eyes"], "bySelf": bySelf]]
    }
    private func call(_ f: Fixture, action: String = "create", form: String = "single", channel: String = "#design",
                      toolID: ToolCallID = "names", bySelf: Bool = false) throws -> NormalizedToolCall {
        let trigger: Any = form == "single" ? slack(channel, bySelf: bySelf) : [
            slack(channel), slack("#engineering"), ["type": "cron", "schedule": "@daily"]
        ]
        var fields: [String: Any] = ["target": "routine", "action": action, "name": "Reviewed name",
            "prompt": "Review future events", "trigger": trigger]
        if action == "update" { fields["id"] = f.routine.id.uuidString }
        return try .init(id: toolID, name: "update_state", argumentsJSON: JSONSerialization.data(withJSONObject: fields))
    }
    private func ids(_ trigger: AutomationTrigger) -> [String] {
        switch trigger {
        case .platform(.slack(let value)): [value.channel]
        case .anyOf(let values): values.flatMap(ids)
        default: []
        }
    }

    @Test(arguments: ["create", "update"], ["single", "mixed"])
    func approvalReceivesCanonicalIDsAndReceiptReplaysWithoutAnotherLookup(action: String, form: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let before = await f.automations.list(), connectionBytes = try Data(contentsOf: f.root.appending(path: "channels.json"))
        let session = f.session(authorize: { sender, change, _, _ in
            #expect(sender.id == f.owner.id)
            #expect(change.resolvedSlackNames.map(\.name) == (form == "single" ? ["#design"] : ["#design", "#engineering"]))
            #expect(change.resolvedSlackNames.allSatisfy { $0.connectionID == f.connection.id && $0.connectionName == "Owned workspace" })
            let unchanged = await f.automations.list()
            expectNoDifference(unchanged, before)
            await f.probe.record(change)
        })
        defer { session.close() }
        let tool = session.tools(for: f.owner.id)[2], request = try call(f, action: action, form: form)
        #expect(tool.descriptor.description?.contains("#channel-name") == true)
        _ = try JSONSerialization.jsonObject(with: tool.descriptor.inputSchema)
        let result = try await tool.execute(request, context: f.context)
        #expect(!result.isError)
        let saved = await f.automations.list().first { $0.name == "Reviewed name" }
        let accepted = try #require(saved)
        expectNoDifference(ids(accepted.trigger).sorted(), form == "single" ? ["C123"] : ["C123", "C456"])
        #expect(accepted.lastRunAt == nil && accepted.enabled == (action == "create"))
        try await f.channels.commitCredential(connectionID: f.connection.id) { _ in (result: (), changed: false) }
        let replay = try await tool.execute(request, context: f.context)
        expectNoDifference(replay, result)
        if form == "single" {
            let exactReplay = try await tool.execute(call(f, action: action, channel: "C123"), context: f.context)
            expectNoDifference(exactReplay, result)
        }
        let reads = await f.probe.reads, changes = await f.probe.changes
        expectNoDifference(reads, 1); expectNoDifference(changes.count, 1)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "channels.json")), connectionBytes)
        let reopened = try AutomationService(storeURL: f.root.appending(path: "automations.json"))
        let durable = await reopened.list().first { $0.id == accepted.id }, history = await reopened.history(automationID: accepted.id)
        expectNoDifference(durable?.trigger, accepted.trigger); expectNoDifference(history, [])
    }

    @Test(arguments: ["configuration-aba", "credential", "disable", "connector"])
    func approvedNamesRemainGuardedAtTheFinalStorageHop(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try Data(contentsOf: f.root.appending(path: "automations.json"))
        let session = f.session(commit: { change, lifetime in
            if mode == "configuration-aba" {
                var changed = f.connection; changed.accountLabel = "COTHER"
                _ = try await f.channels.saveConnection(changed); _ = try await f.channels.saveConnection(f.connection)
            }
            if mode == "credential" { try await f.channels.commitCredential(connectionID: f.connection.id) { _ in (result: (), changed: false) } }
            if mode == "disable" { try await f.channels.setConnectionEnabled(id: f.connection.id, enabled: false) }
            if mode == "connector" { await f.channels.register(RoutineDirectoryConnector(probe: f.probe)) }
            return try await f.automations.applyStateChange(change, lifetime: lifetime)
        })
        defer { session.close() }
        await #expect(throws: CancellationError.self) {
            try await session.tools(for: f.owner.id)[2].execute(call(f), context: f.context)
        }
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "automations.json")), before)
        let changes = await f.probe.changes
        expectNoDifference(changes.count, 1)
    }

    @Test(arguments: ["missing", "ambiguous", "by-self", "user-name"])
    func unresolvedNamesAndUnsupportedIdentityNeverReachApproval(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        if mode == "ambiguous" { await f.probe.set([.init(id: "C123", name: "design"), .init(id: "C456", name: "design")]) }
        let session = f.session(); defer { session.close() }
        let before = try Data(contentsOf: f.root.appending(path: "automations.json"))
        await #expect(throws: (any Error).self) {
            try await session.tools(for: f.owner.id)[2].execute(
                call(f, channel: mode == "missing" ? "#missing" : mode == "user-name" ? "@alice" : "#design",
                     bySelf: mode == "by-self"), context: f.context)
        }
        let changes = await f.probe.changes, reads = await f.probe.reads
        expectNoDifference(changes, [])
        expectNoDifference(reads, ["missing", "ambiguous"].contains(mode) ? 1 : 0)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "automations.json")), before)
    }

    @Test func failedSaveCanRetryTheSameRequestWithoutStackingTheSameConnectionLock() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let file = f.root.appending(path: "automations.json"), backup = f.root.appending(path: "backup.json")
        let session = f.session(); defer { session.close() }
        let tool = session.tools(for: f.owner.id)[2], request = try call(f)
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await tool.execute(request, context: f.context) }
        try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: backup, to: file)
        let result = try await tool.execute(request, context: f.context)
        #expect(!result.isError)
        let accepted = await f.automations.list().filter { $0.name == "Reviewed name" }
        expectNoDifference(accepted.count, 1)
    }

    @Test func duplicateCanonicalTargetKeepsItsOriginalRequestFingerprintReserved() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let session = f.session(); defer { session.close() }
        let tool = session.tools(for: f.owner.id)[2]
        _ = try await tool.execute(call(f), context: f.context)
        await f.probe.set([.init(id: "C123", name: "renamed"), .init(id: "C456", name: "engineering")])
        await #expect(throws: AgentProfileChangeError.duplicate) {
            try await tool.execute(call(f, channel: "#renamed", toolID: "renamed"), context: f.context)
        }
        await #expect(throws: AgentProfileChangeError.duplicate) {
            try await tool.execute(call(f, channel: "C123", toolID: "exact"), context: f.context)
        }
        let accepted = await f.automations.list().filter { $0.name == "Reviewed name" }
        expectNoDifference(accepted.count, 1)
    }
}
