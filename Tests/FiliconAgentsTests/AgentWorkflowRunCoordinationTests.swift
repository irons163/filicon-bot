import Darwin
import Foundation
import Testing
@testable import FiliconAgents

private actor WorkflowRunGate: AgentWorkflowStepExecutor {
    private var waiting: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var started = false

    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        started = true
        observer?.resume(); observer = nil
        await withCheckedContinuation { waiting = $0 }
        return "done"
    }
    func waitForStart() async {
        if !started { await withCheckedContinuation { observer = $0 } }
    }
    func release() { waiting?.resume(); waiting = nil }
}

private struct WorkflowRunImmediate: AgentWorkflowStepExecutor {
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String { "done" }
}

private actor WorkflowRunCounter: AgentWorkflowStepExecutor {
    private(set) var count = 0
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String { count += 1; return "done" }
}

private actor WorkflowParentCancellationGate: AgentWorkflowStepExecutor {
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private(set) var calls: [Int] = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        calls.append(request.stepIndex)
        if request.stepIndex == 0 {
            observer?.resume(); observer = nil
            await withCheckedContinuation { waiter = $0 }
        }
        return "done"
    }
    func waitForStart() async { if calls.isEmpty { await withCheckedContinuation { observer = $0 } } }
    func release() { waiter?.resume(); waiter = nil }
}

private final class WorkflowRunWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private let failAt: Int
    init(failAt: Int) { self.failAt = failAt }
    func inject() throws {
        let shouldFail = lock.withLock { writes += 1; return writes == failAt }
        if shouldFail { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class WorkflowRunHiddenWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private let file: URL
    private let backup: URL
    private var armed = true
    init(file: URL, backup: URL) { self.file = file; self.backup = backup }
    func inject() throws {
        let shouldFail = lock.withLock { let value = armed; armed = false; return value }
        guard shouldFail else { return }
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        throw CocoaError(.fileWriteUnknown)
    }
}

private final class WorkflowRunStartWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var started = false
    private var armed = true
    var isWaiting: Bool { lock.withLock { started } }
    func checkpoint() {
        let shouldWait = lock.withLock { let value = armed; armed = false; started = value; return value }
        if shouldWait { releaseSignal.wait() }
    }
    func release() { releaseSignal.signal() }
}

@Suite("Workflow run cross-process coordination", .timeLimit(.minutes(1)))
struct AgentWorkflowRunCoordinationTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appending(path: "filicon-workflow-runs-cas-\(UUID())") }
    private func workflow(_ id: String) -> AgentWorkflow { .init(id: id, name: id, steps: [.prompt("Run")]) }

    @Test func staleRuntimeCannotOverwriteAnotherRunsHistory() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let first = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let second = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let one = await first.runManual(workflow("one"))
        let two = await second.runManual(workflow("two"))
        #expect(one.status == .succeeded && two.status == .succeeded)
        let restored = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let runs = await restored.runs()
        #expect(Set(runs.map(\.id)) == Set([one.id, two.id]))
        #expect(runs.allSatisfy { $0.status == .succeeded })
    }

    @Test func reopeningDoesNotInterruptLiveRunAndMergesItsCompletion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), gate = WorkflowRunGate()
        let first = try AgentWorkflowRuntime(executor: gate, historyURL: file)
        let flow = workflow("one")
        let running = Task { await first.runManual(flow) }
        await gate.waitForStart()
        let second = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(await second.runs().first?.status == .running)
        let other = await second.runManual(workflow("two"))
        await gate.release()
        let finished = await running.value
        #expect(finished.status == .succeeded && other.status == .succeeded)
        let restored = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let runs = await restored.runs()
        #expect(Set(runs.map(\.id)) == Set([finished.id, other.id]))
        #expect(runs.allSatisfy { $0.status == .succeeded })
    }

    @Test func separateRuntimesCannotReplayTheSameRunTwice() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), flow = workflow("one")
        let creator = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let original = await creator.runManual(flow)
        let first = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let second = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        func attempt(_ runtime: AgentWorkflowRuntime) async -> Result<AgentWorkflowRun, AgentWorkflowError> {
            do { return .success(try await runtime.replay(runID: original.id, workflow: flow)) }
            catch let error as AgentWorkflowError { return .failure(error) }
            catch { Issue.record("Unexpected replay error: \(error)"); return .failure(.malformed("unexpected")) }
        }
        async let a = attempt(first)
        async let b = attempt(second)
        let results = await [a, b]
        #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(results.filter { if case .failure(.replayRejected) = $0 { true } else { false } }.count == 1)
        let restored = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let replays = await restored.runs().filter { if case .replay(let id) = $0.origin { id == original.id } else { false } }
        #expect(replays.count == 1)
    }

    @Test func disabledWorkflowReplayIsAlsoConsumedAtomically() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), flow = workflow("one")
        let creator = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let original = await creator.runManual(flow)
        let first = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let second = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        var disabled = flow; disabled.isEnabled = false
        #expect(try await first.replay(runID: original.id, workflow: disabled).status == .failed)
        await #expect(throws: AgentWorkflowError.replayRejected) { try await second.replay(runID: original.id, workflow: disabled) }
    }

    @Test func anotherRuntimeCannotStartAnAlreadyLiveWorkflow() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), gate = WorkflowRunGate(), flow = workflow("one")
        let first = try AgentWorkflowRuntime(executor: gate, historyURL: file)
        let running = Task { await first.runManual(flow) }
        await gate.waitForStart()
        let second = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let denied = await second.runManual(flow)
        #expect(denied.status == .failed && denied.failure == AgentWorkflowError.concurrentUpdate.localizedDescription)
        await gate.release()
        let finished = await running.value
        #expect(finished.status == .succeeded)
        let restored = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(Set(await restored.runs().map(\.id)) == Set([denied.id, finished.id]))
    }

    @Test(arguments: [false, true]) func cancellingCallerStopsSubsequentSteps(persisted: Bool) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = WorkflowParentCancellationGate()
        let runtime = try persisted
            ? AgentWorkflowRuntime(executor: gate, historyURL: root.appending(path: "runs.json"))
            : AgentWorkflowRuntime(executor: gate)
        let flow = AgentWorkflow(id: "one", name: "One", steps: [.prompt("first"), .prompt("second")])
        let running = Task { await runtime.runManual(flow) }
        await gate.waitForStart()
        running.cancel()
        await gate.release()
        #expect(await running.value.status == .cancelled)
        #expect(await gate.calls == [0])
    }

    @Test func cancellationDuringDurableAdmissionDoesNotStartSteps() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = WorkflowRunStartWriteGate(), counter = WorkflowRunCounter()
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: root.appending(path: "runs.json"),
                                               afterHistoryWrite: { gate.checkpoint() })
        let flow = workflow("one")
        let running = Task { await runtime.runManual(flow) }
        defer { gate.release() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !gate.isWaiting && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gate.isWaiting, "The durable admission did not reach the checkpoint")
        running.cancel(); gate.release()
        #expect(await running.value.status == .cancelled)
        #expect(await counter.count == 0)
        let reopened = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: root.appending(path: "runs.json"))
        #expect(await reopened.runs().first?.status == .cancelled)
    }

    @Test func knownCompletionIsRetriedAfterTemporaryStorageFailure() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), backup = root.appending(path: "runs-backup.json")
        let gate = WorkflowRunGate(), flow = workflow("one")
        let runtime = try AgentWorkflowRuntime(executor: gate, historyURL: file)
        let running = Task { await runtime.runManual(flow) }
        await gate.waitForStart()
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await gate.release()
        let reported = await running.value
        #expect(reported.status == .failed)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        let recovered = await runtime.runs()
        #expect(recovered.first?.id == reported.id && recovered.first?.status == .succeeded)
        let reopened = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(await reopened.runs().first?.status == .succeeded)
    }

    @Test func ambiguousReservationIsReadBackBeforeExecuting() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), counter = WorkflowRunCounter(), fault = WorkflowRunWriteFault(failAt: 1)
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file, afterHistoryWrite: { try fault.inject() })
        let result = await runtime.runManual(workflow("one"))
        #expect(result.status == .succeeded)
        #expect(await counter.count == 1)
        let reopened = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let runs = await reopened.runs()
        #expect(runs.count == 1 && runs.first?.id == result.id && runs.first?.status == .succeeded)
    }

    @Test func ambiguousCompletionIsAcknowledgedWithoutRepeatingTheRun() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), counter = WorkflowRunCounter(), fault = WorkflowRunWriteFault(failAt: 2)
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file, afterHistoryWrite: { try fault.inject() })
        let reported = await runtime.runManual(workflow("one"))
        #expect(reported.status == .failed)
        #expect(await counter.count == 1)
        let recovered = await runtime.runs()
        #expect(recovered.count == 1 && recovered.first?.id == reported.id && recovered.first?.status == .succeeded)
        let reopened = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(await reopened.runs().first?.status == .succeeded)
        #expect(await counter.count == 1)
    }

    @Test func unreadableAmbiguousReservationIsAbandonedBeforeLaterWork() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), backup = root.appending(path: "runs-backup.json")
        let counter = WorkflowRunCounter(), fault = WorkflowRunHiddenWriteFault(file: file, backup: backup)
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file, afterHistoryWrite: { try fault.inject() })
        let reported = await runtime.runManual(workflow("one"))
        #expect(reported.status == .failed)
        #expect(await counter.count == 0)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        let recovered = await runtime.runs()
        #expect(recovered.allSatisfy { $0.status == .failed })
        #expect(recovered.contains { $0.failure == "Could not confirm workflow admission." })
        #expect(recovered.contains { $0.id == reported.id })
        let reopened = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(await reopened.runs().allSatisfy { $0.status == .failed })
    }

    @Test func independentProcessExitRecoversItsRun() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), gate = WorkflowRunGate(), flow = workflow("one")
        let first = try AgentWorkflowRuntime(executor: gate, historyURL: file)
        let running = Task { await first.runManual(flow) }
        defer { Task { await gate.release() } }
        await gate.waitForStart()
        let run = try #require(await first.runs().first)
        let owner = UUID()
        let ownerFile = root.appending(path: ".runs.json.owners").appending(path: "\(owner.uuidString).lock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('D'); sys.stdout.flush()
        """, ownerFile.path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        let processID = process.processIdentifier
        var completed = false
        defer { try? input.fileHandleForWriting.close(); if !completed && process.isRunning { process.terminate() } }
        func signal() throws -> Data? {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            try #require(Darwin.poll(&descriptor, 1, 5_000) > 0, "Timed out waiting for the isolated process")
            return try output.fileHandleForReading.read(upToCount: 1)
        }
        #expect(try signal() == Data("R".utf8))
        try AgentWorkflowSafePersistence.withStoreLock(file, fileManager: .default) {
            var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var owners = try #require(raw["owners"] as? [String: String])
            owners[run.id.uuidString] = owner.uuidString; raw["owners"] = owners
            try JSONSerialization.data(withJSONObject: raw).write(to: file, options: .atomic)
        }
        let observer = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        #expect(await observer.runs().first?.status == .running)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try signal() == Data("D".utf8))
        let deadline = ContinuousClock.now + .seconds(5)
        var exited = false
        while ContinuousClock.now < deadline {
            if Darwin.kill(processID, 0) == -1 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(exited, "The isolated owner process did not exit")
        completed = true
        let recovered = try #require(await observer.runs().first)
        #expect(recovered.status == .failed && recovered.failure == "Interrupted by app restart.")
        await gate.release()
        #expect(await running.value.status == .failed)
    }

    @Test func independentProcessStoreLockBlocksExecutionAdmission() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), counter = WorkflowRunCounter(), flow = workflow("one")
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'a+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        """, root.appending(path: ".runs.json.lock").path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
        try #require(Darwin.poll(&descriptor, 1, 5_000) > 0)
        #expect(try output.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
        let running = Task { await runtime.runManual(flow) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await counter.count == 0)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(await running.value.status == .succeeded)
        #expect(await counter.count == 1)
    }

    @Test(arguments: ["symlink", "hardlink"])
    func unsafeOwnerFileCannotBeUsedForRecovery(kind: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: ".runs.json.owners")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json"), outside = root.appending(path: "outside")
        try Data("untouched".utf8).write(to: outside)
        let owner = UUID(), ownerFile = directory.appending(path: "\(owner.uuidString).lock")
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: ownerFile, withDestinationURL: outside) }
        else { try #require(Darwin.link(outside.path, ownerFile.path) == 0) }
        let run = AgentWorkflowRun(workflowID: "one", generation: 1, origin: .manual)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(AgentWorkflowRunDocument(runs: [run], owners: [run.id.uuidString: owner])).write(to: file)
        #expect(throws: (any Error).self) { _ = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file) }
        #expect(try Data(contentsOf: outside) == Data("untouched".utf8))
    }

    @Test(arguments: ["owners-null", "foreign-owner", "generations-null", "generation-behind"])
    func corruptedCoordinationMetadataDoesNotExecuteOrOverwrite(kind: String) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), counter = WorkflowRunCounter(), flow = workflow("one")
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file)
        #expect(await runtime.runManual(flow).status == .succeeded)
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        switch kind {
        case "owners-null": raw["owners"] = NSNull()
        case "foreign-owner": raw["owners"] = [UUID().uuidString: UUID().uuidString]
        case "generations-null": raw["generations"] = NSNull()
        default: raw["generations"] = [flow.id: 0]
        }
        let corrupt = try JSONSerialization.data(withJSONObject: raw)
        try corrupt.write(to: file, options: .atomic)
        #expect(throws: (any Error).self) { _ = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file) }
        #expect(await runtime.runManual(flow).status == .failed)
        #expect(await counter.count == 1)
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func legacyUnownedRunningRecordIsRecovered() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json")
        let run = AgentWorkflowRun(workflowID: "one", generation: 1, origin: .manual)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(AgentWorkflowRunDocument(runs: [run])).write(to: file)
        let runtime = try AgentWorkflowRuntime(executor: WorkflowRunImmediate(), historyURL: file)
        let restored = try #require(await runtime.runs().first)
        #expect(restored.id == run.id && restored.status == .failed)
        #expect(restored.failure == "Interrupted by app restart.")
    }
}
