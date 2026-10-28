import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit

private actor ExecutionGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var nextObserver = 0
    private var entryObservers: [Int: AsyncStream<Void>.Continuation] = [:]
    var isWaiting: Bool { !waiters.isEmpty }
    func wait() async {
        if opened { return }
        await withCheckedContinuation {
            waiters.append($0)
            entered = true
            let observers = entryObservers.values
            entryObservers.removeAll()
            for observer in observers { observer.yield(()); observer.finish() }
        }
    }
    func waitForEntry(onWaiting: @Sendable () -> Void = {}) async throws {
        try Task.checkCancellation()
        if entered { return }
        let token = nextObserver
        nextObserver += 1
        let entry = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        entryObservers[token] = entry.continuation
        defer { entryObservers[token] = nil; entry.continuation.finish() }
        onWaiting()
        for await _ in entry.stream {
            try Task.checkCancellation()
            return
        }
        throw CancellationError()
    }
    func open() {
        opened = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor ExecutionLog {
    var values: [String] = []
    private var nextObserver = 0
    private var observers: [Int: (String, AsyncStream<Void>.Continuation)] = [:]
    func append(_ value: String) {
        values.append(value)
        let matches = observers.filter { $0.value.0 == value }
        for (token, observer) in matches {
            observers[token] = nil
            observer.1.yield(())
            observer.1.finish()
        }
    }
    func waitFor(_ value: String, onWaiting: @Sendable () -> Void = {}) async throws {
        try Task.checkCancellation()
        if values.contains(value) { return }
        let token = nextObserver
        nextObserver += 1
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[token] = (value, events.continuation)
        defer { observers[token] = nil; events.continuation.finish() }
        onWaiting()
        for await _ in events.stream {
            try Task.checkCancellation()
            return
        }
        throw CancellationError()
    }
}

private struct ExecutionLaneState: Equatable {
    let isActive: Bool
    let queuedCount: Int
    init(_ snapshot: AgentExecutionScheduler.Snapshot) {
        isActive = snapshot.isActive; queuedCount = snapshot.queuedCount
    }
    init(isActive: Bool, queuedCount: Int) {
        self.isActive = isActive; self.queuedCount = queuedCount
    }
}

private struct ScheduledProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "scheduled-test", displayName: "Scheduled test", requiresAPIKey: false, supportsToolCalling: false)
    let log: ExecutionLog
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await log.append("provider")
                continuation.yield(.textDelta("done")); continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct SlowCleanupTool: ToolExecutor {
    let descriptor = ToolDescriptor(name: "slow-cleanup")
    let gate: ExecutionGate
    let log: ExecutionLog
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        await gate.wait()
        await log.append("tool cleanup finished")
        return .init(callID: call.id, content: [.text("done")])
    }
}

private actor LateToolCallback {
    private var callback: (@Sendable (NormalizedToolCall) async throws -> NormalizedToolResult)?
    func save(_ callback: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) { self.callback = callback }
    func invoke() async throws {
        _ = try await callback?(.init(id: "late-call", name: "slow-cleanup", argumentsJSON: Data("{}".utf8)))
    }
}

private struct CleanupProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "cleanup-test", displayName: "Cleanup test", requiresAPIKey: false)
    let log: ExecutionLog
    var late: LateToolCallback?
    var heldConversationID: UUID?
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let late { await late.save(executeTool) }
                    else if request.messages.last?.text == "first" || request.conversationID == heldConversationID {
                        _ = try await executeTool(.init(id: "slow", name: "slow-cleanup", argumentsJSON: Data("{}".utf8)))
                    } else { await log.append("next provider") }
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { reason in
                task.cancel()
                if case .cancelled = reason { Task { await log.append("transport cancelled") } }
            }
        }
    }
}

@Suite("Agent execution lanes", .timeLimit(.minutes(1)))
struct AgentExecutionSchedulerTests {
    private let agentID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
    private let otherID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ predicate: @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await predicate(), sourceLocation: sourceLocation)
    }

    @Test func entryObserversWaitWithoutReleasingTheHeldOperation() async throws {
        let gate = ExecutionGate()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let observers = (0..<3).map { _ in Task { try await gate.waitForEntry { signal.yield(()) } } }
        defer {
            observers.forEach { $0.cancel() }
            Task { await gate.open() }
        }
        var readiness = ready.makeAsyncIterator()
        for _ in 0..<3 { try #require(await readiness.next() != nil) }
        signal.finish()
        let operation = Task { await gate.wait() }
        for observer in observers { try await observer.value }
        #expect(await gate.isWaiting)
        try await gate.waitForEntry()
        #expect(await gate.isWaiting)
        await gate.open()
        await operation.value
        #expect(await gate.isWaiting == false)
    }

    @Test func cancellingEntryObservationDoesNotCancelTheGateOrOtherObservers() async throws {
        let gate = ExecutionGate()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let cancelled = Task { try await gate.waitForEntry { signal.yield(()); signal.finish() } }
        for await _ in ready { break }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let (nextReady, nextSignal) = AsyncStream<Void>.makeStream()
        let survivor = Task { try await gate.waitForEntry { nextSignal.yield(()); nextSignal.finish() } }
        defer { survivor.cancel(); Task { await gate.open() } }
        for await _ in nextReady { break }
        let operation = Task { await gate.wait() }
        try await survivor.value
        #expect(await gate.isWaiting)
        await gate.open()
        await operation.value
    }

    @Test func logObservationRequiresExactEventAndSurvivesObserverCancellation() async throws {
        let log = ExecutionLog()
        let (ready, signal) = AsyncStream<Void>.makeStream()
        let cancelled = Task { try await log.waitFor("expected") { signal.yield(()); signal.finish() } }
        for await _ in ready { break }
        await log.append("other")
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let (nextReady, nextSignal) = AsyncStream<Void>.makeStream()
        let survivor = Task { try await log.waitFor("expected") { nextSignal.yield(()); nextSignal.finish() } }
        defer { survivor.cancel() }
        for await _ in nextReady { break }
        await log.append("expected")
        try await survivor.value
        try await log.waitFor("expected")
        let values = await log.values
        expectNoDifference(values, ["other", "expected"])
    }

    @Test func sameAgentIsFIFOWhileOtherAgentsCanRun() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let first = Task { try await scheduler.withExclusiveAccess(agentID: agentID) {
            await log.append("first start"); await gate.wait(); await log.append("first end")
        } }
        try await gate.waitForEntry()
        let second = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("second") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let third = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("third") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 2 }
        try await scheduler.withExclusiveAccess(agentID: otherID) { await log.append("independent") }
        let before = await log.values
        expectNoDifference(before, ["first start", "independent"])
        await gate.open()
        try await first.value; try await second.value; try await third.value
        let after = await log.values
        expectNoDifference(after, ["first start", "independent", "first end", "second", "third"])
    }

    @Test func priorityWaitsForBackgroundCleanupAndDoesNotReplayIt() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) {
            await gate.wait()
            #expect(Task.isCancelled)
            await log.append("cleanup")
        } }
        try await gate.waitForEntry()
        let ordinary = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await log.append("ordinary") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let urgent = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) { await log.append("priority") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 2 }
        let before = await log.values
        expectNoDifference(before, [])
        await gate.open()
        await #expect(throws: AgentExecutionSuperseded.self) { try await owner.value }
        try await urgent.value; try await ordinary.value
        let after = await log.values
        expectNoDifference(after, ["cleanup", "priority", "ordinary"])
    }

    @Test func followUpKeepsTheAgentLaneUntilInterruptedCleanupCompletes() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog(), registry = ProviderRegistry()
        await registry.register(ScheduledProvider(log: log))
        let first = TurnCoordinator(registry: registry, agentScheduler: scheduler)
        let second = TurnCoordinator(registry: registry, agentScheduler: scheduler)
        let background = Task {
            try await first.send(request: .init(conversationID: otherID, modelID: "test", messages: []),
                providerID: "scheduled-test", agentID: agentID, agentLane: .background,
                followUp: { await gate.wait(); return nil }) { _ in }
        }
        defer { background.cancel(); Task { await gate.open() } }
        try await gate.waitForEntry()
        let human = Task {
            try await second.send(request: .init(conversationID: agentID, modelID: "test", messages: []),
                providerID: "scheduled-test", agentID: agentID, agentLane: .user, priority: true) { _ in }
        }
        defer { human.cancel() }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let before = await log.values; expectNoDifference(before, ["provider"])
        await gate.open()
        await #expect(throws: AgentExecutionSuperseded.self) { try await background.value }
        try await human.value
        let after = await log.values; expectNoDifference(after, ["provider", "provider"])
    }

    @Test func priorityProtectsActiveAndQueuedUserTurnsAndKeepsPriorityFIFO() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: agentID) {
            await gate.wait(); #expect(!Task.isCancelled); await log.append("user")
        } }
        try await gate.waitForEntry()
        let queuedUser = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("queued user") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let ordinary = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background) { await log.append("ordinary") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 2 }
        let first = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) { await log.append("first") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 3 }
        let second = Task { try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) { await log.append("second") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 4 }
        await gate.open()
        try await owner.value; try await queuedUser.value; try await ordinary.value; try await first.value; try await second.value
        let values = await log.values
        expectNoDifference(values, ["user", "queued user", "first", "second", "ordinary"])
    }

    @Test func cancelledPriorityCannotRunOrInterruptAnotherAgent() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: otherID, lane: .background) {
            await gate.wait(); #expect(!Task.isCancelled)
        } }
        try await gate.waitForEntry()
        let cancelled = Task {
            await gate.wait()
            try await scheduler.withExclusiveAccess(agentID: otherID, lane: .background, priority: true) { await log.append("stale priority") }
        }
        cancelled.cancel()
        try await scheduler.withExclusiveAccess(agentID: agentID, lane: .background, priority: true) { await log.append("other agent") }
        await gate.open(); try await owner.value
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let values = await log.values
        expectNoDifference(values, ["other agent"])
    }

    @Test func cancellingQueuedWorkDoesNotCancelTheActiveOwner() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let first = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await gate.wait() } }
        try await gate.waitForEntry()
        let cancelled = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("must not run") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let state = await scheduler.snapshot(agentID: agentID)
        #expect(state.isActive)
        expectNoDifference(state.queuedCount, 0)
        await gate.open(); try await first.value
        try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("next") }
        let entries = await log.values
        expectNoDifference(entries, ["next"])
    }

    @Test func cancellationDoesNotUnlockAnOperationThatIsStillUnwinding() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let first = Task { try await scheduler.withExclusiveAccess(agentID: agentID) {
            await gate.wait() // Deliberately ignores cancellation until released.
            await log.append("cleanup finished")
        } }
        try await gate.waitForEntry()
        first.cancel()
        let second = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("next") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let blocked = await log.values
        expectNoDifference(blocked, [])
        await gate.open()
        await #expect(throws: CancellationError.self) { try await first.value }
        try await second.value
        let entries = await log.values
        expectNoDifference(entries, ["cleanup finished", "next"])
    }

    @Test func failuresReleaseTheLaneAndCancelAllNeverRevivesQueuedWork() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        await #expect(throws: ProviderError.invalidResponse) {
            try await scheduler.withExclusiveAccess(agentID: agentID) { throw ProviderError.invalidResponse }
        }
        let first = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await gate.wait() } }
        try await gate.waitForEntry()
        let queued = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("stale account") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        await scheduler.cancelAll()
        await #expect(throws: CancellationError.self) { try await queued.value }
        let next = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("new account") } }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        await gate.open()
        await #expect(throws: CancellationError.self) { try await first.value }
        try await next.value
        let entries = await log.values
        expectNoDifference(entries, ["new account"])
    }

    @Test func alreadyCancelledCallerNeverEnqueues() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let task = Task {
            await gate.wait()
            try await scheduler.withExclusiveAccess(agentID: agentID) { await log.append("must not run") }
        }
        try await gate.waitForEntry()
        task.cancel(); await gate.open()
        await #expect(throws: CancellationError.self) { try await task.value }
        let entries = await log.values
        expectNoDifference(entries, [])
    }

    @Test func turnTimeoutStartsAfterAcquiringTheAgentLane() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let registry = ProviderRegistry()
        await registry.register(ScheduledProvider(log: log))
        let coordinator = TurnCoordinator(registry: registry, agentScheduler: scheduler)
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await gate.wait() } }
        try await gate.waitForEntry()
        let turn = Task {
            try await coordinator.send(request: .init(conversationID: otherID, modelID: "test", messages: []),
                providerID: "scheduled-test", agentID: agentID, executionTimeout: .milliseconds(200),
                onStart: { await log.append("started") }) { _ in }
        }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        try await Task.sleep(for: .milliseconds(300))
        let before = await log.values
        expectNoDifference(before, [])
        await gate.open(); try await owner.value; try await turn.value
        let after = await log.values
        expectNoDifference(after, ["started", "provider"])
    }

    @Test func coordinatorCancelsOnlyItsOwnWaitingConversation() async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let registry = ProviderRegistry()
        await registry.register(ScheduledProvider(log: log))
        let coordinator = TurnCoordinator(registry: registry, agentScheduler: scheduler)
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: agentID) { await gate.wait() } }
        try await gate.waitForEntry()
        let cancelled = Task {
            try await coordinator.send(request: .init(conversationID: agentID, modelID: "test", messages: []),
                                       providerID: "scheduled-test", agentID: agentID) { _ in }
        }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        let survivor = Task {
            try await coordinator.send(request: .init(conversationID: otherID, modelID: "test", messages: []),
                                       providerID: "scheduled-test", agentID: agentID) { _ in }
        }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 2 }
        await coordinator.cancel(conversationID: agentID)
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await gate.open(); try await owner.value; try await survivor.value
        let entries = await log.values
        expectNoDifference(entries, ["provider"])
    }

    @Test(arguments: [false, true]) func cancelledToolLoopHoldsAgentLaneUntilHostToolCleanupFinishes(priority: Bool) async throws {
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let registry = ProviderRegistry()
        await registry.register(CleanupProvider(log: log))
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog([SlowCleanupTool(gate: gate, log: log)]), agentScheduler: scheduler)
        let first = Task {
            try await coordinator.send(request: .init(conversationID: agentID, modelID: "test", messages: [.init(role: .user, text: "first")]),
                                       providerID: "cleanup-test", agentID: agentID, agentLane: .background) { _ in }
        }
        try await gate.waitForEntry()
        let next = Task {
            try await coordinator.send(request: .init(conversationID: otherID, modelID: "test", messages: [.init(role: .user, text: "next")]),
                                       providerID: "cleanup-test", agentID: agentID, agentLane: .background, priority: priority) { _ in }
        }
        try await waitUntil { await scheduler.snapshot(agentID: agentID).queuedCount == 1 }
        if !priority { await coordinator.cancel(conversationID: agentID) }
        try await log.waitFor("transport cancelled")
        let blocked = await scheduler.snapshot(agentID: agentID)
        expectNoDifference(blocked.queuedCount, 1)
        await gate.open()
        if priority { await #expect(throws: AgentExecutionSuperseded.self) { try await first.value } }
        else { await #expect(throws: CancellationError.self) { try await first.value } }
        try await next.value
        let entries = await log.values
        expectNoDifference(entries.filter { $0 != "transport cancelled" }, ["tool cleanup finished", "next provider"])
    }

    @Test(arguments: [false, true], [false, true]) func humanPriorityPreemptsGroupMemberOnlyAfterHostToolCleanup(delegated: Bool, independentHost: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-priority-host-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = independentHost ? root.appending(path: "locks") : nil
        let scheduler = AgentExecutionScheduler(crossProcessDirectory: directory), gate = ExecutionGate(), log = ExecutionLog()
        let otherScheduler = independentHost ? AgentExecutionScheduler(crossProcessDirectory: directory) : scheduler
        let registry = ProviderRegistry()
        await registry.register(CleanupProvider(log: log, heldConversationID: otherID))
        let coordinator = TurnCoordinator(registry: registry,
            toolCatalog: ToolCatalog([SlowCleanupTool(gate: gate, log: log)]), agentScheduler: scheduler)
        let humanCoordinator = independentHost ? TurnCoordinator(registry: registry,
            toolCatalog: ToolCatalog([SlowCleanupTool(gate: gate, log: log)]), agentScheduler: otherScheduler) : coordinator
        let profile = AgentProfile(id: agentID, name: "Worker", providerID: "cleanup-test", modelID: "test",
            createdAt: Date(timeIntervalSince1970: 100))
        let user = RoomMessage(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            groupID: otherID, senderID: nil, text: "first", createdAt: Date(timeIntervalSince1970: 101))
        let peer = RoomMessage(id: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
            groupID: otherID, senderID: UUID(uuidString: "55555555-5555-5555-5555-555555555555")!,
            text: "peer task", createdAt: Date(timeIntervalSince1970: 102))
        let room = AgentGroup(id: otherID, name: "Room", memberIDs: [agentID])
        let context = GroupTurnContext(group: room, members: [.init(profile)], respondingMemberIDs: [agentID],
            round: 0, newMessageIDs: [user.id])
        let responder = GroupConversationResponder(groupID: otherID, registry: registry, coordinator: coordinator,
            delegatedMessage: delegated ? peer : nil)
        let group = Task {
            try await responder.respond(agent: profile, history: [user], context: context, onTools: { _ in })
        }
        var human: Task<Void, any Error>?
        do {
            try await waitUntil { await gate.isWaiting }
            human = Task {
                try await humanCoordinator.send(request: .init(conversationID: agentID, modelID: "test",
                    messages: [.init(role: .user, text: "human request")]), providerID: "cleanup-test",
                    agentID: agentID, agentLane: .user, priority: true) { _ in }
            }
            try await waitUntil {
                let snapshot = await otherScheduler.snapshot(agentID: agentID)
                return independentHost ? snapshot.isActive : snapshot.queuedCount == 1
            }
            try await waitUntil { await log.values.contains("transport cancelled") }
            let blocked = await scheduler.snapshot(agentID: agentID)
            expectNoDifference(ExecutionLaneState(blocked), .init(isActive: true, queuedCount: independentHost ? 0 : 1))
            let beforeCleanup = await log.values
            expectNoDifference(beforeCleanup, ["transport cancelled"])
            await gate.open()
            await #expect(throws: AgentExecutionSuperseded.self) { try await group.value }
            try await human?.value
            let completed = await log.values
            expectNoDifference(completed, ["transport cancelled", "tool cleanup finished", "next provider"])
            try await waitUntil { await scheduler.snapshot(agentID: agentID).isActive == false }
            let idle = await scheduler.snapshot(agentID: agentID)
            expectNoDifference(ExecutionLaneState(idle), .init(isActive: false, queuedCount: 0))
        } catch {
            group.cancel(); human?.cancel()
            await gate.open()
            _ = await group.result
            _ = await human?.result
            throw error
        }
    }

    @Test func providerCannotExecuteToolsAfterItsTurnHasFinished() async throws {
        let registry = ProviderRegistry(), log = ExecutionLog(), gate = ExecutionGate(), late = LateToolCallback()
        await registry.register(CleanupProvider(log: log, late: late))
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog([SlowCleanupTool(gate: gate, log: log)]))
        try await coordinator.send(request: .init(conversationID: agentID, modelID: "test", messages: []),
                                   providerID: "cleanup-test", agentID: agentID) { _ in }
        await #expect(throws: CancellationError.self) { try await late.invoke() }
        let waiting = await gate.isWaiting
        #expect(!waiting)
    }

    @Test(arguments: [false, true]) func queuedSubagentCanBeSteeredOrCancelledBeforeItStarts(cancel: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-scheduler-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profile = try await agents.create(name: "Worker")
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let service = SubagentService(agents: agents, scheduler: scheduler)
        let owner = Task { try await scheduler.withExclusiveAccess(agentID: profile.id) { await gate.wait() } }
        try await gate.waitForEntry()
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { prompt, _ in
            await log.append(prompt)
            return .completed(text: "done", usage: .init())
        }, interruption: { _ in await log.append("interrupt") })
        let id = try await service.launch(.init(agentID: profile.id, title: "Fixture", prompt: "original", parentToolCallID: "test", depth: 0),
                                          parentRunID: agentID, parentScope: .init(), runtime: runtime)
        try await waitUntil { await scheduler.snapshot(agentID: profile.id).queuedCount == 1 }
        let queued = await service.status(id)
        expectNoDifference(queued?.status, .queued)
        if cancel { await service.cancel(id) }
        else {
            try await service.steer(id, message: "updated task")
            let entries = await log.values
            expectNoDifference(entries, []) // No interrupt of an unrelated lane owner.
        }
        await gate.open(); try await owner.value; await service.drain()
        let result = await service.status(id), entries = await log.values
        expectNoDifference(result?.status, cancel ? .cancelled : .succeeded)
        if cancel { expectNoDifference(entries, []) }
        else {
            expectNoDifference(entries.count, 1)
            #expect(entries.first?.contains("original") == true)
            #expect(entries.first?.contains("updated task") == true)
        }
    }

    @Test(arguments: [false, true]) func cancelAllInterruptsOnlyTheExecutingSubagentAndRejectsQueuedWork(runtimeThrowsOnStop: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-scheduler-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profile = try await agents.create(name: "Worker")
        let scheduler = AgentExecutionScheduler(), gate = ExecutionGate(), log = ExecutionLog()
        let service = SubagentService(agents: agents, scheduler: scheduler)
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { prompt, _ in
            await log.append(prompt); await gate.wait()
            if runtimeThrowsOnStop { throw ProviderError.transport("Shell exited after interruption") }
            return .interrupted
        }, interruption: { _ in await log.append("interrupt"); await gate.open() })
        let first = try await service.launch(.init(agentID: profile.id, title: "First", prompt: "first", parentToolCallID: "first", depth: 0),
                                             parentRunID: agentID, parentScope: .init(), runtime: runtime)
        try await gate.waitForEntry()
        let queued = try await service.launch(.init(agentID: profile.id, title: "Queued", prompt: "must not start", parentToolCallID: "queued", depth: 0),
                                              parentRunID: agentID, parentScope: .init(), runtime: runtime)
        try await waitUntil { await scheduler.snapshot(agentID: profile.id).queuedCount == 1 }
        // Account transitions cancel the lane and actively interrupt runtimes
        // that require their own stop hook (for example a shell process).
        await scheduler.cancelAll(); await service.cancelAll(); await service.drain()
        let firstState = await service.status(first), queuedState = await service.status(queued)
        let entries = await log.values
        expectNoDifference(firstState?.status, .cancelled)
        expectNoDifference(queuedState?.status, .cancelled)
        expectNoDifference(entries, ["first", "interrupt"])
    }

    @Test(arguments: [false, true]) func steeringAtCompletionIsNotLostAndStillHonorsTokenBudget(exhaustBudget: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-steering-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents), gate = ExecutionGate(), log = ExecutionLog()
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { prompt, _ in
            await log.append(prompt)
            if prompt == "original" { await gate.wait() }
            // A transport may already have produced its final response when
            // interruption arrives. Completion must not discard accepted steering.
            return .completed(text: prompt == "original" ? "old result" : "redirected", usage: .init(inputTokens: 2, outputTokens: 1))
        }, interruption: { _ in await log.append("interrupt") })
        let id = try await service.launch(.init(agentID: profile.id, title: "Fixture", prompt: "original", parentToolCallID: "test", depth: 0,
                                                maximumTokens: exhaustBudget ? 2 : 10),
                                          parentRunID: agentID, parentScope: .init(), runtime: runtime)
        do {
            try await gate.waitForEntry()
            try await service.steer(id, message: "change course")
        } catch {
            await service.cancel(id); await gate.open(); await service.drain()
            throw error
        }
        await gate.open(); await service.drain()
        let result = await service.status(id), entries = await log.values
        let prompts = entries.filter { $0 != "interrupt" }
        expectNoDifference(result?.status, exhaustBudget ? .failed : .succeeded)
        expectNoDifference(prompts.count, exhaustBudget ? 1 : 2)
        expectNoDifference(result?.usage, exhaustBudget ? .init(inputTokens: 2, outputTokens: 1) : .init(inputTokens: 4, outputTokens: 2))
        if !exhaustBudget {
            #expect(prompts.last?.contains("change course") == true)
            expectNoDifference(result?.result, "redirected")
        }
        let wakes = await agents.pendingWakes(parentRunID: agentID)
        expectNoDifference(wakes.map(\.workID), [id])
        expectNoDifference(wakes.map(\.status), [exhaustBudget ? .failed : .succeeded])
    }

    @Test func cancellationWinsOverPendingSteeringEvenIfTransportCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-steering-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents), gate = ExecutionGate(), log = ExecutionLog()
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { prompt, _ in
            await log.append(prompt); await gate.wait()
            return .completed(text: "must not publish", usage: .init())
        }, interruption: { _ in })
        let id = try await service.launch(.init(agentID: profile.id, title: "Fixture", prompt: "original", parentToolCallID: "test", depth: 0),
                                          parentRunID: agentID, parentScope: .init(), runtime: runtime)
        do {
            try await gate.waitForEntry()
            try await service.steer(id, message: "must not run")
        } catch {
            await service.cancel(id); await gate.open(); await service.drain()
            throw error
        }
        await service.cancel(id); await gate.open(); await service.drain()
        let result = await service.status(id), entries = await log.values
        expectNoDifference(result?.status, .cancelled)
        expectNoDifference(entries, ["original"])
        let wakes = await agents.pendingWakes(parentRunID: agentID)
        expectNoDifference(wakes.map(\.workID), [])
    }
}
