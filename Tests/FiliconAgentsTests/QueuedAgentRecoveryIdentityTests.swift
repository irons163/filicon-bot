import Foundation
import Testing
@testable import FiliconAgents

@Suite("Queued agent recovery identity")
struct QueuedAgentRecoveryIdentityTests {
    @Test func restoredIdentityRejectsEditsEvenIfReverted() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "queued-agent-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json")
        let original = try AgentService(storeURL: url)
        let profile = try await original.create(name: "Synthetic", instructions: "private fixture instructions")
        let (token, originalLease) = try await original.captureQueuedRecoveryIdentity(profile)
        let data = try JSONEncoder().encode(token)
        #expect(!String(decoding: data, as: UTF8.self).contains("private fixture instructions"))
        let reopened = try AgentService(storeURL: url)
        let restored = try await reopened.restoreQueuedRecoveryIdentity(JSONDecoder().decode(QueuedAgentRecoveryIdentity.self, from: data))
        try originalLease.check()
        try restored.check()
        try await reopened.setUnreadCount(id: profile.id, count: 5)
        try restored.check()
        var changed = try #require(await reopened.profile(id: profile.id))
        changed.instructions = "changed"
        try await reopened.update(changed)
        changed.instructions = profile.instructions
        try await reopened.update(changed)
        #expect(throws: (any Error).self) { try restored.check() }
        do {
            _ = try await reopened.restoreQueuedRecoveryIdentity(token)
            Issue.record("A reverted persona must not restore the old authorization")
        } catch is CancellationError {} catch { Issue.record("Unexpected error: \(error)") }
    }

    @Test func restoredFenceTracksCrossInstanceChangesAndArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "queued-agent-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json")
        let first = try AgentService(storeURL: url)
        let profile = try await first.create(name: "Synthetic")
        let (token, _) = try await first.captureQueuedRecoveryIdentity(profile)
        let second = try AgentService(storeURL: url)
        let restored = try await second.restoreQueuedRecoveryIdentity(token)
        var changed = profile
        changed.archivedAt = .now
        try await first.update(changed)
        #expect(throws: (any Error).self) { try restored.check() }
        do {
            _ = try await second.restoreQueuedRecoveryIdentity(token)
            Issue.record("Archived persona must not restore old authorization")
        } catch is CancellationError {} catch { Issue.record("Unexpected error: \(error)") }
    }
}
