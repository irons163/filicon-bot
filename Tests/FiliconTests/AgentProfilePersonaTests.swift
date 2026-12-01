import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Profile changes retain their turn identity")
struct AgentProfilePersonaTests {
    @Test(arguments: ["CreateAgent", "UpdateAgent", "update_state"], ["approval-owner", "approval-peer", "approval-unrelated", "commit-owner", "commit-peer", "commit-unrelated"])
    func profileChangeRetainsTurnAtCommit(operation: String, scenario: String) async throws {
        let phase = scenario.hasPrefix("approval-") ? "approval" : "commit"
        let mode = String(scenario.split(separator: "-").last!)
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-profile-persona-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "agents.json")
        let agents = try AgentService(storeURL: file)
        let owner = try await agents.create(name: "Owner")
        let peer = try await agents.create(name: "Peer")
        let ownerLease = try await agents.captureDirectTurnIdentity(owner)
        let peerLease = try await agents.captureDirectTurnIdentity(peer)
        let lease = try ownerLease.inheriting(peerLease)
        let other = try AgentService(storeURL: file)
        let changePersona: @Sendable () async throws -> Void = {
            if mode == "unrelated" {
                _ = try await agents.create(name: "Unrelated")
            } else {
                let original = mode == "owner" ? owner : peer
                var changed = original; changed.instructions = "Temporary external change"
                try await other.update(changed); try await other.update(original)
                do { _ = try await agents.create(name: "Conflicting writer"); Issue.record("Expected stale write") }
                catch { }
            }
        }
        let origin = UUID()
        let session = AgentManagementSession(originID: origin, agents: agents,
            authorize: { _, _, _, _ in if phase == "approval" { try await changePersona() } },
            commit: { change, lifetime in
                if phase == "commit" { try await changePersona() }
                return try await agents.applyProfileChange(change, lifetime: lifetime)
            })
        let index = operation == "CreateAgent" ? 0 : operation == "UpdateAgent" ? 1 : 2
        let fields: [String: String] = operation == "CreateAgent" ? ["name": "Approved name"] :
            operation == "UpdateAgent" ? ["agent_id": peer.id.uuidString, "name": "Approved name"] :
            ["target": "profile", "action": "set", "name": "Approved name"]
        let call = try NormalizedToolCall(id: "profile", name: .init(rawValue: operation), argumentsJSON: JSONEncoder().encode(fields))
        let tool = session.tools(for: owner.id, executionLease: lease)[index]
        if mode == "unrelated" { _ = try await tool.execute(call, context: .init(conversationID: origin)) }
        else { await #expect(throws: (any Error).self) { _ = try await tool.execute(call, context: .init(conversationID: origin)) } }
        let reopened = try AgentService(storeURL: file)
        let profiles = await reopened.list()
        #expect(profiles.contains { $0.name == "Approved name" } == (mode == "unrelated"))
    }
}
