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
    }
}

/// A separate host advertises a live priority submission using the same
/// shared-lock protocol. Termination models a crashed host.
private final class PriorityProcess {
    let process = Process()
    let input = Pipe()
    let marker: URL
    init(directory: URL, agentID: UUID, exclusive: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        marker = directory.deletingLastPathComponent().appending(path: "priority-ready-\(UUID())")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX if sys.argv[3] == 'exclusive' else fcntl.LOCK_SH)
with open(sys.argv[2], 'w') as signal: signal.write('ready')
sys.stdin.buffer.read(1)
""", directory.appending(path: agentID.uuidString.lowercased() + ".priority").path, marker.path, exclusive ? "exclusive" : "shared"]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "C"]
        process.standardInput = input; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
    func finish() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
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
        holder.process.terminate()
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
        holder.process.terminate()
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

    @Test func independentSchedulersInterruptBackgroundButWaitForItsCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-hosts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), first = AgentExecutionScheduler(crossProcessDirectory: directory)
        let second = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let held = Task { try await first.withExclusiveAccess(agentID: agentID, lane: .background) { await probe.hold() } }
        defer { held.cancel(); Task { await probe.release() } }
        try await waitUntil { await probe.entries.contains("held") }
        let urgent = Task { try await second.withExclusiveAccess(agentID: agentID, lane: .user, priority: true) { await probe.record("priority") } }
        defer { urgent.cancel() }
        try await Task.sleep(for: .milliseconds(200))
        let before = await probe.entries; expectNoDifference(before, ["held"])
        await probe.release()
        await #expect(throws: AgentExecutionSuperseded.self) { try await held.value }
        try await urgent.value
        let after = await probe.entries; expectNoDifference(after, ["held", "priority"])
    }

    @Test func locallyQueuedPriorityWorkDoesNotInterruptAnOlderPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-fifo-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: root.appending(path: "locks"))
        let user = ProcessLockProbe(), first = ProcessLockProbe(), log = ProcessLockProbe()
        let current = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .user) { await user.hold() } }
        defer { current.cancel(); Task { await user.release(); await first.release() } }
        try await waitUntil { await user.entries.contains("held") }
        let older = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await first.hold(); await log.record("older")
        } }
        defer { older.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let newer = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await log.record("newer")
        } }
        defer { newer.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 2 }
        await user.release(); try await current.value
        try await waitUntil { await first.entries.contains("held") }
        try await Task.sleep(for: .milliseconds(200))
        await first.release()
        try await older.value; try await newer.value
        let values = await log.entries; expectNoDifference(values, ["older", "newer"])
    }

    @Test func laterLocalPriorityDoesNotInterruptAnAlreadyRunningPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-running-local-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: root.appending(path: "locks"))
        let first = ProcessLockProbe(), log = ProcessLockProbe()
        let older = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await first.hold(); await log.record("older")
        } }
        defer { older.cancel(); Task { await first.release() } }
        try await waitUntil { await first.entries.contains("held") }
        let newer = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .user, priority: true) {
            await log.record("newer")
        } }
        defer { newer.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        await first.release()
        try await older.value; try await newer.value
        let entries = await log.entries
        expectNoDifference(entries, ["older", "newer"])
    }

    @Test func remotePriorityDoesNotInterruptAnAlreadyRunningPriority() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-running-remote-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks")
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), first = ProcessLockProbe()
        let older = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await first.hold()
        } }
        defer { older.cancel(); Task { await first.release() } }
        try await waitUntil { await first.entries.contains("held") }
        let remote = try PriorityProcess(directory: directory, agentID: agentID)
        defer { remote.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: remote.marker.path) }
        try await Task.sleep(for: .milliseconds(200))
        await first.release()
        try await older.value
    }

    @Test func independentHostsRunAnAdmittedPriorityBeforeTheNextOne() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-running-hosts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks")
        let firstHost = AgentExecutionScheduler(crossProcessDirectory: directory)
        let secondHost = AgentExecutionScheduler(crossProcessDirectory: directory)
        let first = ProcessLockProbe(), log = ProcessLockProbe()
        let older = Task { try await firstHost.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await first.hold(); await log.record("older")
        } }
        defer { older.cancel(); Task { await first.release() } }
        try await waitUntil { await first.entries.contains("held") }
        let newer = Task { try await secondHost.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await log.record("newer")
        } }
        defer { newer.cancel() }
        let path = directory.appending(path: agentID.uuidString.lowercased() + ".priority").path
        try await waitUntil {
            let fd = Darwin.open(path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
            return errno == EWOULDBLOCK || errno == EAGAIN
        }
        try await Task.sleep(for: .milliseconds(150))
        await first.release()
        try await older.value; try await newer.value
        let entries = await log.entries
        expectNoDifference(entries, ["older", "newer"])
    }

    @Test(arguments: [false, true])
    func admittedPriorityStillRespectsCancellationAndReleasesItsLane(cancelAll: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-running-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: root.appending(path: "locks"))
        let first = ProcessLockProbe(), log = ProcessLockProbe()
        let older = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) {
            await withTaskCancellationHandler { await first.hold() } onCancel: { Task { await log.record("cancelled") } }
        } }
        defer { older.cancel(); Task { await first.release() } }
        try await waitUntil { await first.entries.contains("held") }
        if cancelAll { await scheduler.cancelAll() } else { older.cancel() }
        try await waitUntil { await log.entries.contains("cancelled") }
        await first.release()
        await #expect(throws: CancellationError.self) { try await older.value }
        try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) { await log.record("fresh") }
        let entries = await log.entries
        expectNoDifference(entries, ["cancelled", "fresh"])
    }

    @Test func remotePriorityInterruptsOnlyBackgroundAndCrashClearsItsSignal() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-process-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), scheduler = AgentExecutionScheduler(crossProcessDirectory: directory)
        let probe = ProcessLockProbe()
        let background = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await probe.hold() } }
        defer { background.cancel(); Task { await probe.release() } }
        try await waitUntil { await probe.entries.contains("held") }
        let process = try PriorityProcess(directory: directory, agentID: agentID)
        defer { process.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: process.marker.path) }
        try await Task.sleep(for: .milliseconds(200))
        await probe.release()
        await #expect(throws: AgentExecutionSuperseded.self) { try await background.value }
        let ordinary = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await probe.record("ordinary") } }
        defer { ordinary.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        let before = await probe.entries; expectNoDifference(before, ["held"])
        try await scheduler.withExclusiveAccess(agentID: otherID, lane: .background) { await probe.record("other") }
        let otherHost = AgentExecutionScheduler(crossProcessDirectory: directory)
        try await otherHost.withExclusiveAccess(agentID: agentID, lane: .user) { await probe.record("user") }
        process.process.terminate()
        try await ordinary.value
        let after = await probe.entries; expectNoDifference(after, ["held", "other", "user", "ordinary"])
    }

    @Test func remotePriorityDoesNotInterruptActiveUserWork() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-user-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), scheduler = AgentExecutionScheduler(crossProcessDirectory: directory)
        let probe = ProcessLockProbe()
        let user = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .user) { await probe.hold() } }
        defer { user.cancel(); Task { await probe.release() } }
        try await waitUntil { await probe.entries.contains("held") }
        let process = try PriorityProcess(directory: directory, agentID: agentID)
        defer { process.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: process.marker.path) }
        try await Task.sleep(for: .milliseconds(150))
        await probe.release(); try await user.value
    }

    @Test func accountTransitionCancelsPriorityStillRegistering() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-register-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), process = try PriorityProcess(directory: directory, agentID: agentID, exclusive: true)
        defer { process.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: process.marker.path) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let waiting = Task { try await scheduler.withExclusiveAccess(agentID: agentID, priority: true) { await probe.record("ran") } }
        defer { waiting.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        await scheduler.cancelAll()
        process.process.terminate()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        let entries = await probe.entries; #expect(entries.isEmpty)
    }

    @Test func prioritySubmissionAdvertisesToAnIndependentHost() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-advertise-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), holder = try ExecutionLockHolder(directory: directory, agentID: agentID)
        defer { holder.finish() }
        try await waitUntil { FileManager.default.fileExists(atPath: holder.marker.path) }
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        let urgent = Task { try await scheduler.withExclusiveAccess(agentID: agentID, priority: true) { await probe.record("priority") } }
        defer { urgent.cancel() }
        let path = directory.appending(path: agentID.uuidString.lowercased() + ".priority").path
        try await waitUntil {
            let fd = Darwin.open(path, O_RDWR | O_CLOEXEC)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
            return errno == EWOULDBLOCK || errno == EAGAIN
        }
        let before = await probe.entries; #expect(before.isEmpty)
        holder.process.terminate()
        try await urgent.value
        let after = await probe.entries; expectNoDifference(after, ["priority"])
    }

    @Test func unsafePriorityCoordinationFileFailsClosed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agent-priority-unsafe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "locks"), target = root.appending(path: "target")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("PRIVATE".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: agentID.uuidString.lowercased() + ".priority"), withDestinationURL: target)
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), probe = ProcessLockProbe()
        await #expect(throws: (any Error).self) {
            try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await probe.record("ran") }
        }
        let entries = await probe.entries; #expect(entries.isEmpty)
        expectNoDifference(try Data(contentsOf: target), Data("PRIVATE".utf8))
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
