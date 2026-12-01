import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Agent state changes retain their turn identity")
struct AgentStatePersonaTests {
    @Test(arguments: ["avatar", "settings", "project"], ["approval-owner", "approval-peer", "approval-unrelated", "commit-owner", "commit-peer", "commit-unrelated"])
    func stateChangeRetainsTurnAtCommit(target: String, scenario: String) async throws {
        let phase = scenario.hasPrefix("approval-") ? "approval" : "commit"
        let mode = String(scenario.split(separator: "-").last!)
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-state-persona-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "agents.json")
        let agents = try AgentService(storeURL: file)
        let owner = try await agents.create(name: "Owner", avatar: .pet(.dewey))
        let peer = try await agents.create(name: "Peer")
        let ownerLease = try await agents.captureDirectTurnIdentity(owner)
        let peerLease = try await agents.captureDirectTurnIdentity(peer)
        let lease = try ownerLease.inheriting(peerLease)
        let other = try AgentService(storeURL: file)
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
        let session = AgentManagementSession(originID: origin, agents: agents,
            authorizeAvatar: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitAvatar: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                return try await agents.applyAvatarChange(change, lifetime: lifetime)
            }, authorizeSettings: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitSettings: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                return try await agents.applySettingsChange(change, lifetime: lifetime)
            }, authorizeProject: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commitProject: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                try await agents.applyProjectChange(change, lifetime: lifetime)
            })
        let fields: [String: Any]
        switch target {
        case "avatar": fields = ["target": "avatar", "action": "set", "pet_id": "hoots"]
        case "settings": fields = ["target": "settings", "action": "set", "notify_on_updates": !owner.notifyOnAgentUpdates]
        default: fields = ["target": "project", "action": "create", "project": "test-project", "name": "Test project"]
        }
        let call = try NormalizedToolCall(id: "state", name: "update_state", argumentsJSON: JSONSerialization.data(withJSONObject: fields))
        let tool = session.tools(for: owner.id, executionLease: lease)[2]
        if mode == "unrelated" { _ = try await tool.execute(call, context: .init(conversationID: origin)) }
        else { await #expect(throws: (any Error).self) { _ = try await tool.execute(call, context: .init(conversationID: origin)) } }
        let reopened = try AgentService(storeURL: file)
        let profile = try #require(await reopened.profile(id: owner.id))
        switch target {
        case "avatar": #expect((profile.avatar == .pet(.hoots)) == (mode == "unrelated"))
        case "settings": #expect((profile.notifyOnAgentUpdates != owner.notifyOnAgentUpdates) == (mode == "unrelated"))
        default: #expect((await reopened.projects(accountID: "local").count == 1) == (mode == "unrelated"))
        }
    }
}
