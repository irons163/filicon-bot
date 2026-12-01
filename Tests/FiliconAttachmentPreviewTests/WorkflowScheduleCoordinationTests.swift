import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
@testable import Filicon

private actor ScheduledRunProbe: AgentWorkflowStepExecutor {
    private(set) var runs: [UUID] = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        runs.append(request.runID)
        return "completed"
    }
}

private actor ScheduledParallelProbe: AgentWorkflowStepExecutor {
    private var blocked: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var started: Set<String> = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        started.insert(request.workflowID)
        if request.workflowID == "a-slow", !released { await withCheckedContinuation { blocked = $0 } }
        return "completed"
    }
    func release() { released = true; blocked?.resume(); blocked = nil }
}

private actor SchedulePumpProbe {
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var starts = 0
    private(set) var completions = 0
    func tick() async {
        starts += 1
        if starts == 1, !released { await withCheckedContinuation { firstWaiter = $0 } }
        completions += 1
    }
    func release() { released = true; firstWaiter?.resume(); firstWaiter = nil }
}

private actor SchedulePumpCancellationProbe {
    private(set) var started = false
    private(set) var cancelled = false
    func tick() async {
        started = true
        do { try await Task.sleep(for: .seconds(3_600)) }
        catch { cancelled = Task.isCancelled }
    }
}

private actor ScheduleTestClock {
    var now: Date
    init(_ now: Date) { self.now = now }
    func set(_ value: Date) { now = value }
}

@Suite("Persistent workflow schedules", .timeLimit(.minutes(1)))
@MainActor struct WorkflowScheduleCoordinationTests {
    @Test func twoInstancesUseOneIntervalAndDoNotRepeatTheSameOccurrence() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-coordination-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeURL = root.appending(path: "workflows.json"), historyURL = root.appending(path: "runs.json")
        let workflow = AgentWorkflow(id: "scheduled-fixture", agentID: UUID(), name: "Scheduled fixture",
            trigger: .schedule("@every 1m"), steps: [.prompt("One scheduled operation")])
        let storeA = try AgentWorkflowStore(persistenceURL: storeURL)
        _ = try await storeA.create(workflow)
        let storeB = try AgentWorkflowStore(persistenceURL: storeURL)
        let probe = ScheduledRunProbe()
        let a = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let b = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        a.workflowService = WorkflowService(store: storeA, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: historyURL))
        b.workflowService = WorkflowService(store: storeB, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: historyURL))
        a.workflows = [workflow]; b.workflows = [workflow]
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        await a.runWorkflowScheduleTick(now: start)
        await b.runWorkflowScheduleTick(now: start.addingTimeInterval(5))
        #expect(a.workflowNextRuns["@every 1m"] == b.workflowNextRuns["@every 1m"])
        await a.runWorkflowScheduleTick(now: start.addingTimeInterval(60))
        await b.runWorkflowScheduleTick(now: start.addingTimeInterval(65))
        #expect(await probe.runs.count == 1)
    }

    @Test func editingTextKeepsTheDeadlineButDisableAndReenableResetsIt() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-coordination-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let original = try await store.create(.init(id: "scheduled-fixture", agentID: UUID(), name: "Fixture",
            trigger: .schedule("@every 1m"), steps: [.prompt("first")]))
        let probe = ScheduledRunProbe()
        let runtime = try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json"))
        let service = WorkflowService(store: store, runtime: runtime)
        let start = Date(timeIntervalSince1970: 1_800_000_000), zone = TimeZone(secondsFromGMT: 0)!
        let first = try await service.scheduleTick(at: start, timeZone: zone)
        #expect(first.nextRuns["@every 1m"] == start.addingTimeInterval(60))
        let firstVersion = try #require(await store.verifiedSnapshot().scheduleRevisions[original.id])
        var edited = original; edited.steps = [.prompt("edited")]
        _ = try await service.update(id: original.id, with: edited)
        let editedVersion = try #require(await store.verifiedSnapshot().scheduleRevisions[original.id])
        #expect(editedVersion == firstVersion)
        let afterEdit = try await service.scheduleTick(at: start.addingTimeInterval(20), timeZone: zone)
        #expect(afterEdit.nextRuns["@every 1m"] == first.nextRuns["@every 1m"])
        _ = try await service.setEnabled(false, id: original.id)
        _ = try await service.setEnabled(true, id: original.id)
        let reenabledVersion = try #require(await store.verifiedSnapshot().scheduleRevisions[original.id])
        #expect(reenabledVersion != firstVersion)
        let afterReenable = try await service.scheduleTick(at: start.addingTimeInterval(60), timeZone: zone)
        #expect(afterReenable.runs.isEmpty)
        #expect(afterReenable.nextRuns["@every 1m"] == start.addingTimeInterval(120))
        #expect(await probe.runs.isEmpty)
    }

    @Test func simultaneousInstancesAdmitOneRunPerWorkflow() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-coordination-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "workflows.json"), history = root.appending(path: "runs.json")
        let aStore = try AgentWorkflowStore(persistenceURL: url)
        for id in ["first", "second"] {
            _ = try await aStore.create(.init(id: id, agentID: UUID(), name: id,
                                             trigger: .schedule("@every 1m"), steps: [.prompt("test")]))
        }
        let bStore = try AgentWorkflowStore(persistenceURL: url), probe = ScheduledRunProbe()
        let a = WorkflowService(store: aStore, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        let b = WorkflowService(store: bStore, runtime: try AgentWorkflowRuntime(executor: probe, historyURL: history))
        let start = Date(timeIntervalSince1970: 1_800_000_000), zone = TimeZone(secondsFromGMT: 0)!
        _ = try await a.scheduleTick(at: start, timeZone: zone)
        let due = start.addingTimeInterval(60)
        async let first = a.scheduleTick(at: due, timeZone: zone)
        async let second = b.scheduleTick(at: due, timeZone: zone)
        let results = try await [first, second]
        #expect(results.flatMap(\.runs).count == 2)
        #expect(Set(results.flatMap(\.runs).map(\.workflowID)) == Set(["first", "second"]))
        #expect(await probe.runs.count == 2)
        let again = try await b.scheduleTick(at: due, timeZone: zone)
        #expect(again.runs.isEmpty)
        #expect(await probe.runs.count == 2)
    }

    @Test func aWaitingWorkflowDoesNotBlockAnotherDueWorkflow() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-parallel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        for id in ["a-slow", "b-fast"] {
            _ = try await store.create(.init(id: id, agentID: UUID(), name: id,
                                             trigger: .schedule("@every 1m"), steps: [.prompt("test")]))
        }
        let probe = ScheduledParallelProbe()
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        let now = Date(timeIntervalSince1970: 1_800_000_000), zone = TimeZone(secondsFromGMT: 0)!
        _ = try await service.scheduleTick(at: now, timeZone: zone)
        let tick = Task { try await service.scheduleTick(at: now.addingTimeInterval(60), timeZone: zone) }
        let deadline = ContinuousClock.now + .seconds(2)
        while await probe.started.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await probe.started == Set(["a-slow", "b-fast"]))
        await probe.release()
        let result = try await tick.value
        #expect(result.runs.count == 2 && result.runs.allSatisfy { $0.status == .succeeded })
    }

    @Test func schedulerClockContinuesWhileAnEarlierTickIsWaiting() async throws {
        let (pulses, continuation) = AsyncStream<Void>.makeStream()
        let probe = SchedulePumpProbe()
        let pump = Task {
            await WorkflowSchedulePump.run(tick: { await probe.tick() }, wait: {
                for await _ in pulses { return }
                throw CancellationError()
            })
        }
        let firstDeadline = ContinuousClock.now + .seconds(2)
        while await probe.starts < 1, ContinuousClock.now < firstDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.starts == 1)
        continuation.yield(())
        let secondDeadline = ContinuousClock.now + .seconds(2)
        while await probe.completions < 1, ContinuousClock.now < secondDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.starts == 2)
        #expect(await probe.completions == 1)
        pump.cancel()
        continuation.finish()
        await probe.release()
        await pump.value
        #expect(await probe.completions == 2)
    }

    @Test func stoppingSchedulerCancelsItsInFlightTicks() async throws {
        let probe = SchedulePumpCancellationProbe()
        let pump = Task {
            await WorkflowSchedulePump.run(tick: { await probe.tick() },
                                           wait: { try await Task.sleep(for: .seconds(3_600)) })
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await probe.started), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.started)
        pump.cancel()
        await pump.value
        #expect(await probe.cancelled)
    }

    @Test func laterDeadlineRunsWhilePreviousTickIsWaiting() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-clock-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await store.create(.init(id: "a-slow", agentID: UUID(), name: "Slow",
                                         trigger: .schedule("@every 1m"), steps: [.prompt("wait")]))
        _ = try await store.create(.init(id: "b-fast", agentID: UUID(), name: "Fast",
                                         trigger: .schedule("@every 2m"), steps: [.prompt("go")]))
        let probe = ScheduledParallelProbe(), zone = TimeZone(secondsFromGMT: 0)!
        let service = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await service.scheduleTick(at: start, timeZone: zone)
        let clock = ScheduleTestClock(start.addingTimeInterval(60))
        let (pulses, continuation) = AsyncStream<Void>.makeStream()
        let pump = Task {
            await WorkflowSchedulePump.run(tick: {
                _ = try? await service.scheduleTick(at: await clock.now, timeZone: zone)
            }, wait: {
                for await _ in pulses { return }
                throw CancellationError()
            })
        }
        let firstDeadline = ContinuousClock.now + .seconds(3)
        while !(await probe.started.contains("a-slow")), ContinuousClock.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await probe.started.contains("a-slow"))
        await clock.set(start.addingTimeInterval(120))
        continuation.yield(())
        let secondDeadline = ContinuousClock.now + .seconds(3)
        while !(await service.runs().contains(where: { $0.workflowID == "b-fast" && $0.status == .succeeded })),
              ContinuousClock.now < secondDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await service.runs().contains { $0.workflowID == "b-fast" && $0.status == .succeeded })
        pump.cancel(); continuation.finish(); await probe.release(); await pump.value
        #expect(await service.runs().filter { $0.workflowID == "b-fast" }.count == 1)
    }

    @Test func lateTickCompletionCannotRestoreAnOlderDisplayedDeadline() async throws {
        let root = TestScratch.directory.appending(path: "workflow-schedule-display-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await store.create(.init(id: "a-slow", agentID: UUID(), name: "Slow",
                                         trigger: .schedule("@every 1m"), steps: [.prompt("wait")]))
        _ = try await store.create(.init(id: "b-fast", agentID: UUID(), name: "Fast",
                                         trigger: .schedule("@every 2m"), steps: [.prompt("go")]))
        let probe = ScheduledParallelProbe()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        model.workflowService = WorkflowService(store: store,
            runtime: try AgentWorkflowRuntime(executor: probe, historyURL: root.appending(path: "runs.json")))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        await model.runWorkflowScheduleTick(now: start)
        let first = Task { await model.runWorkflowScheduleTick(now: start.addingTimeInterval(60)) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await probe.started.contains("a-slow")), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await probe.started.contains("a-slow"))
        await model.runWorkflowScheduleTick(now: start.addingTimeInterval(120))
        let expected = start.addingTimeInterval(240)
        #expect(model.workflowNextRuns["@every 2m"] == expected)
        await probe.release(); await first.value
        #expect(model.workflowNextRuns["@every 2m"] == expected)
        #expect(model.workflowRuns.filter { $0.status == .succeeded }.count == 2)
    }
}
