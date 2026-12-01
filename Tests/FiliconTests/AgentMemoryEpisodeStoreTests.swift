import Foundation
import Testing
import CustomDump
@testable import FiliconAgents

@Suite("Episode consent and persistence")
struct AgentMemoryEpisodeStoreTests {
    @Test func concurrentCleanupPreservesEarlierInterruptedRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-merge-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json"), service = try AgentService(storeURL: url)
        let owner = try await service.create(name: "Fixture")
        let off = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        try await service.setMemoryEpisodesEnabled(true, expected: off, lifetime: .init())
        let settings = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let first = UUID(), second = UUID(), keep = UUID()
        for origin in [first, second, keep] {
            try await service.recordMemoryEpisode(settings: settings, originID: origin, exchangeID: origin,
                at: Date(), user: "Private", assistant: "Reply", lifetime: .init())
        }
        let journal = url.appendingPathExtension("episode-cleanup.json")
        let earlier: [[String: String]] = [["accountID": "local", "originID": first.uuidString]]
        try JSONSerialization.data(withJSONObject: earlier).write(to: journal, options: .atomic)
        try await service.clearMemoryEpisodeOrigin(accountID: "local", originID: second, lifetime: .init())
        let reopened = try AgentService(storeURL: url)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: first) == nil)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: second) == nil)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: keep) != nil)
    }

    @Test func pendingCleanupCannotBeBypassedByAnotherInstance() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-pending-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json"), first = try AgentService(storeURL: url)
        let owner = try await first.create(name: "Fixture")
        let off = try await first.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        try await first.setMemoryEpisodesEnabled(true, expected: off, lifetime: .init())
        let settings = try await first.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let origin = UUID()
        try await first.recordMemoryEpisode(settings: settings, originID: origin, exchangeID: origin,
            at: Date(), user: "Private", assistant: "Reply", lifetime: .init())
        let second = try AgentService(storeURL: url)
        let journal = url.appendingPathExtension("episode-cleanup.json")
        let pending: [[String: String]] = [["accountID": "local", "originID": origin.uuidString]]
        try JSONSerialization.data(withJSONObject: pending).write(to: journal, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await second.memoryEpisodeProgress(settings: settings, originID: origin) }
        await #expect(throws: (any Error).self) { _ = try await second.create(name: "Concurrent") }
        let reopened = try AgentService(storeURL: url)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: origin) == nil)
        #expect(await reopened.list().map(\.name) == ["Fixture"])
    }

    @Test func staleCleanupIntentIsMergedByTheCurrentInstance() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-conflict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json"), current = try AgentService(storeURL: url)
        let owner = try await current.create(name: "Fixture")
        let off = try await current.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        try await current.setMemoryEpisodesEnabled(true, expected: off, lifetime: .init())
        let settings = try await current.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let first = UUID(), second = UUID(), keep = UUID()
        for origin in [first, second, keep] {
            try await current.recordMemoryEpisode(settings: settings, originID: origin, exchangeID: origin,
                at: Date(), user: "Private", assistant: "Reply", lifetime: .init())
        }
        let stale = try AgentService(storeURL: url)
        _ = try await current.create(name: "Unrelated")
        await #expect(throws: AgentServiceError.concurrentUpdate) {
            try await stale.clearMemoryEpisodeOrigin(accountID: "local", originID: first, lifetime: .init())
        }
        try await current.clearMemoryEpisodeOrigin(accountID: "local", originID: second, lifetime: .init())
        let reopened = try AgentService(storeURL: url)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: first) == nil)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: second) == nil)
        #expect(try await reopened.memoryEpisodeProgress(settings: settings, originID: keep) != nil)
        #expect(Set(await reopened.list().map(\.name)) == ["Fixture", "Unrelated"])
    }

    @Test func malformedCleanupJournalIsNotOverwritten() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-corrupt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json"), service = try AgentService(storeURL: url)
        _ = try await service.create(name: "Fixture")
        let journal = url.appendingPathExtension("episode-cleanup.json"), corrupt = Data("not-json".utf8)
        try corrupt.write(to: journal, options: .atomic)
        await #expect(throws: (any Error).self) {
            try await service.clearMemoryEpisodeOrigin(accountID: "local", originID: UUID(), lifetime: .init())
        }
        await #expect(throws: (any Error).self) { _ = try await service.create(name: "Unexpected") }
        #expect(try Data(contentsOf: journal) == corrupt)
        #expect(await service.list().map(\.name) == ["Fixture"])
    }

    @Test(arguments: [false, true])
    func failedCleanupIsReplayedBeforeReopen(accountWide: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json"), backup = root.appending(path: "backup.json")
        let service = try AgentService(storeURL: url)
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let owner = try await service.create(name: "Fixture", instructions: "", at: date)
        let off = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        try await service.setMemoryEpisodesEnabled(true, expected: off, lifetime: .init())
        let settings = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        for origin in [first, second] {
            try await service.recordMemoryEpisode(settings: settings, originID: origin, exchangeID: origin,
                at: date, user: "Sensitive fixture text for accessibility work", assistant: "Review layout", lifetime: .init())
        }
        try await service.applyMemoryChange(.init(operation: .write,
            memory: .init(accountID: "local", agentID: owner.id, fact: "Keep saved memory", createdAt: date)), lifetime: .init())
        try FileManager.default.moveItem(at: url, to: backup)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await service.clearMemoryEpisodeOrigin(accountID: "local", originID: accountWide ? nil : first, lifetime: .init())
        }
        await #expect(throws: (any Error).self) {
            try await service.memoryEpisodeProgress(settings: settings, originID: first)
        }
        let journal = url.appendingPathExtension("episode-cleanup.json")
        #expect(!String(decoding: try Data(contentsOf: journal), as: UTF8.self).contains("Sensitive"))
        #expect(throws: (any Error).self) { try AgentService(storeURL: url) }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
        let reopened = try AgentService(storeURL: url)
        let cleared = try await reopened.memoryEpisodeProgress(settings: settings, originID: first)
        let untouched = try await reopened.memoryEpisodeProgress(settings: settings, originID: second)
        expectNoDifference(cleared, nil)
        expectNoDifference(untouched?.turns.count ?? 0, accountWide ? 0 : 1)
        let saved = await reopened.memories(accountID: "local", agentID: owner.id)
        expectNoDifference(saved.map(\.fact), ["Keep saved memory"])
        expectNoDifference(String(decoding: try Data(contentsOf: journal), as: UTF8.self), "[]")
        // Corrupt recovery metadata must not silently expose old progress.
        try Data("not-json".utf8).write(to: journal)
        #expect(throws: (any Error).self) { try AgentService(storeURL: url) }
    }

    @Test func legacyStateAndFailedPersistenceDoNotGrantConsent() async throws {
        let legacy = try JSONDecoder().decode(AgentPersistentState.self, from: Data("{}".utf8))
        expectNoDifference(legacy.memoryEpisodeSettings, [])
        expectNoDifference(legacy.memoryEpisodes, [])
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-rollback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json")
        let service = try AgentService(storeURL: url)
        let owner = try await service.create(name: "Fixture", instructions: "", providerID: "fixture", modelID: "fixture",
                                              at: .init(timeIntervalSince1970: 1_900_000_000))
        let disabled = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let cancelled = AgentMemorySuggestionLifetime()
        cancelled.close()
        await #expect(throws: (any Error).self) {
            try await service.setMemoryEpisodesEnabled(true, expected: disabled, lifetime: cancelled)
        }
        let afterCancellation = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        expectNoDifference(afterCancellation, disabled)
        // Make only this isolated fixture's destination unwritable as a file.
        try FileManager.default.moveItem(at: url, to: root.appending(path: "backup.json"))
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await service.setMemoryEpisodesEnabled(true, expected: disabled, lifetime: .init())
        }
        let afterFailure = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        expectNoDifference(afterFailure, disabled)
    }

    @Test func explicitConsentReopenRevocationAndSynthesisExclusion() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "episode-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json")
        let service = try AgentService(storeURL: url)
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let owner = try await service.create(name: "Fixture", instructions: "", providerID: "fixture", modelID: "fixture", at: date)
        let origin = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let exchange = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let disabled = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        #expect(!disabled.enabled)
        func record(_ settings: AgentMemoryEpisodeSettings, on target: AgentService) async throws {
            try await target.recordMemoryEpisode(settings: settings, originID: origin, exchangeID: exchange,
                at: date, user: "Build accessible navigation", assistant: "Use keyboard focus", lifetime: .init())
        }
        await #expect(throws: AgentMemorySuggestionError.stale) { try await record(disabled, on: service) }
        try await service.setMemoryEpisodesEnabled(true, expected: disabled, lifetime: .init())
        let enabled = try await service.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        try await record(enabled, on: service)
        let reopened = try AgentService(storeURL: url)
        try await record(enabled, on: reopened)
        let progress = try await reopened.memoryEpisodeProgress(settings: enabled, originID: origin)
        expectNoDifference(progress?.turns.count, 1)
        expectNoDifference(progress?.turns.first?.user, "Build accessible navigation")
        let other = try await reopened.memoryEpisodeSettings(accountID: "other", agentID: owner.id)
        #expect(!other.enabled)
        let synthesis = try await reopened.memorySynthesisSettings(accountID: "local", agentID: owner.id)
        try await reopened.setMemorySynthesisEnabled(true, expected: synthesis, lifetime: .init())
        await #expect(throws: AgentMemorySuggestionError.stale) { try await record(enabled, on: reopened) }
        let revoked = try await reopened.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        #expect(!revoked.enabled)
        await #expect(throws: AgentMemorySuggestionError.stale) {
            try await reopened.setMemoryEpisodesEnabled(true, expected: revoked, lifetime: .init())
        }
        let activeSynthesis = try await reopened.memorySynthesisSettings(accountID: "local", agentID: owner.id)
        try await reopened.setMemorySynthesisEnabled(false, expected: activeSynthesis, lifetime: .init())
        let afterSynthesis = try await reopened.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        expectNoDifference(afterSynthesis, revoked)
        try await reopened.setMemoryEpisodesEnabled(true, expected: revoked, lifetime: .init())
        let fresh = try await reopened.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
        let cleared = try await reopened.memoryEpisodeProgress(settings: fresh, originID: origin)
        expectNoDifference(cleared, nil)
        try await record(fresh, on: reopened)
        try await reopened.clearMemoryEpisodeOrigin(accountID: "other", originID: origin, lifetime: .init())
        #expect(try await reopened.memoryEpisodeProgress(settings: fresh, originID: origin) != nil)
        try await reopened.clearMemoryEpisodeOrigin(accountID: "local", originID: origin, lifetime: .init())
        let deleted = try await reopened.memoryEpisodeProgress(settings: fresh, originID: origin)
        expectNoDifference(deleted, nil)
        try await record(fresh, on: reopened)
        try await reopened.archive(id: owner.id, at: date)
        try await reopened.restore(id: owner.id, at: date)
        #expect(try await !reopened.memoryEpisodeSettings(accountID: "local", agentID: owner.id).enabled)
    }
}
