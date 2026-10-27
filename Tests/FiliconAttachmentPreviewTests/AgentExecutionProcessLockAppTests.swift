import Foundation
import Testing
import CustomDump
import FiliconAgents
@testable import Filicon

private actor AppLaneProbe {
    var entries: [String] = []
    var continuation: CheckedContinuation<Void, Never>?
    func hold() async { entries.append("first"); await withCheckedContinuation { continuation = $0 } }
    func record(_ value: String) { entries.append(value) }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor @Suite("App execution lane storage", .timeLimit(.minutes(1)))
struct AgentExecutionProcessLockAppTests {
    @Test func appHostsSharingADataRootUseTheSameAgentLane() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "app-agent-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let second = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = UUID(), probe = AppLaneProbe()
        let held = Task { try await first.agentExecutionScheduler.withExclusiveAccess(agentID: agent) { await probe.hold() } }
        defer { held.cancel(); Task { await probe.release() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await probe.entries.contains("first")), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let entered = await probe.entries.contains("first")
        try #require(entered)
        let waiting = Task { try await second.agentExecutionScheduler.withExclusiveAccess(agentID: agent) { await probe.record("second") } }
        defer { waiting.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        let before = await probe.entries; expectNoDifference(before, ["first"])
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "agent-execution-locks/\(agent.uuidString.lowercased()).lock").path))
        await probe.release(); try await held.value; try await waiting.value
        let after = await probe.entries; expectNoDifference(after, ["first", "second"])
    }
}
