import Darwin
import Foundation
import Testing
import CustomDump
import FiliconAgents

private actor ProcessLockProbe {
    var entries: [String] = []
    var continuation: CheckedContinuation<Void, Never>?
    func record(_ value: String) { entries.append(value) }
    func hold() async { entries.append("held"); await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

/// A real separate process obtains the same BSD advisory lock. Its environment
/// is intentionally minimal and contains no user credentials.
private final class ExecutionLockHolder {
    let process = Process()
    let input = Pipe()
    let marker: URL
    init(directory: URL, agentID: UUID) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        marker = directory.deletingLastPathComponent().appending(path: "ready-\(UUID())")
        let lock = directory.appending(path: agentID.uuidString.lowercased() + ".lock")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
with open(sys.argv[2], 'w') as signal: signal.write('ready')
sys.stdin.buffer.read(1)
""", lock.path, marker.path]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "C"]
        process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
    func finish() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

@Suite("Cross-process agent execution lanes", .serialized, .timeLimit(.minutes(1)))
struct AgentExecutionProcessLockTests {
    let agentID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    let otherID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await condition(), sourceLocation: sourceLocation)
    }

    @Test func separateProcessBlocksOnlyItsAgentAndCrashReleasesTheLane() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-lock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), holder = try ExecutionLockHolder(directory: directory, agentID: agentID)
        defer { holder.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: holder.marker.path) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let waiting = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await probe.record("same") } }
        defer { waiting.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).isActive }
        try await scheduler.withExclusiveAccess(agentID: otherID) { await probe.record("other") }
        try await Task.sleep(for: .milliseconds(150))
        let before = await probe.entries; expectNoDifference(before, ["other"])
        holder.process.terminate(); holder.process.waitUntilExit()
        try await waiting.value
        let after = await probe.entries; expectNoDifference(after, ["other", "same"])
    }

    @Test func cancelledWaitNeverExecutesAndPriorityWaitsForTheOtherProcess() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-lock-priority-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), holder = try ExecutionLockHolder(directory: directory, agentID: agentID)
        defer { holder.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: holder.marker.path) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let background = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await probe.record("background") } }
        defer { background.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).isActive }
        let priority = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .user, priority: true) { await probe.record("priority") } }
        defer { priority.cancel() }
        await #expect(throws: AgentExecutionSuperseded.self) { try await background.value }
        try await Task.sleep(for: .milliseconds(150))
        let before = await probe.entries; #expect(before.isEmpty)
        holder.process.terminate(); holder.process.waitUntilExit()
        try await priority.value
        let after = await probe.entries; expectNoDifference(after, ["priority"])
    }

    @Test func cancellationKeepsTheLockUntilTheOperationUnwinds() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-lock-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), scheduler = AgentExecutionScheduler(crossProcessDirectory: directory)
        let probe = ProcessLockProbe()
        let held = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await probe.hold() } }
        defer { held.cancel(); Task { await probe.release() } }
        try await waitUntil { await probe.entries.contains("held") }
        let otherProcess = try ExecutionLockHolder(directory: directory, agentID: agentID)
        defer { otherProcess.finish() }
        held.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: otherProcess.marker.path))
        await probe.release()
        await #expect(throws: CancellationError.self) { try await held.value }
        try await waitUntil { FileManager.default.fileExists(atPath: otherProcess.marker.path) }
    }

    @Test func separateSchedulersInOneProcessAlsoExcludeTheSameAgent() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-lock-hosts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), first = AgentExecutionScheduler(crossProcessDirectory: directory)
        let second = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let held = Task { try await first.withExclusiveAccess(agentID: agentID) { await probe.hold() } }
        defer { held.cancel(); Task { await probe.release() } }
        try await waitUntil { await probe.entries.contains("held") }
        let waiting = Task { try await second.withExclusiveAccess(agentID: agentID) { await probe.record("second") } }
        defer { waiting.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        let before = await probe.entries; expectNoDifference(before, ["held"])
        await probe.release(); try await held.value; try await waiting.value
        let after = await probe.entries; expectNoDifference(after, ["held", "second"])
    }

    @Test(arguments: ["symlink-file", "symlink-directory", "hardlink"])
    func invalidLockFilesFailClosedWithoutTouchingTheirTargets(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-lock-unsafe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = root.appending(path: "locks"), target = root.appending(path: "target")
        try Data("PRIVATE".utf8).write(to: target)
        if mode == "symlink-directory" { try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: root) }
        else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appending(path: agentID.uuidString.lowercased() + ".lock")
            if mode == "symlink-file" { try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target) }
            else { try FileManager.default.linkItem(at: target, to: path) }
        }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        await #expect(throws: (any Error).self) {
            try await scheduler.withExclusiveAccess(agentID: agentID) { await probe.record("ran") }
        }
        let entries = await probe.entries; #expect(entries.isEmpty)
        expectNoDifference(try Data(contentsOf: target), Data("PRIVATE".utf8))
    }
}
