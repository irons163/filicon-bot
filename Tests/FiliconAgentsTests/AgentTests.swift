import Foundation
import AppKit
import Darwin
import Testing
import FiliconDomain
@testable import FiliconAgents

private func readProcessSignal(_ pipe: Pipe) throws -> Data? {
    var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
    try #require(Darwin.poll(&descriptor, 1, 5_000) > 0, "Timed out waiting for the isolated process")
    return try pipe.fileHandleForReading.read(upToCount: 1)
}

private func waitForProcessExit(_ pid: pid_t) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if Darwin.kill(pid, 0) == -1 && errno == ESRCH { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(Bool(false), "The isolated process did not exit")
}

private struct EchoResponder: GroupAgentResponder {
    let passNames: Set<String>
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        passNames.contains(agent.name) ? ["(pass)"] : ["\(agent.name)-\(history.count)"]
    }
}

private struct CrossInstancePersonaResponder: GroupAgentResponder {
    let other: AgentService
    let changesPersona: Bool
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        if changesPersona {
            var changed = agent; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(agent)
        } else {
            _ = try await other.create(name: "Unrelated")
        }
        return ["CROSS_INSTANCE_RESPONSE"]
    }
}

private actor ImmediateSubagentRuntime: SubagentRuntime {
    let text: String
    let usage: Usage
    init(text: String = "done", usage: Usage = .init(inputTokens: 3, outputTokens: 2)) {
        self.text = text
        self.usage = usage
    }
    func run(prompt: String, scope: SubagentExecutionScope) async throws -> SubagentTurnOutcome {
        .completed(text: text, usage: usage)
    }
    func interrupt(reason: String) async {}
}

private actor TypedImmediateRuntime: AgentAsyncTaskRuntime {
    nonisolated let taskKind: AgentTaskKind
    init(_ taskKind: AgentTaskKind) { self.taskKind = taskKind }
    func run(prompt: String, scope: SubagentExecutionScope) async throws -> SubagentTurnOutcome {
        .completed(text: "\(taskKind.rawValue):\(prompt)", usage: .init())
    }
    func interrupt(reason: String) async {}
}

private actor InterruptibleSubagentRuntime: SubagentRuntime {
    private var firstContinuation: CheckedContinuation<SubagentTurnOutcome, Never>?
    private let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private(set) var prompts: [String] = []
    private(set) var interruptReasons: [String] = []

    func run(prompt: String, scope: SubagentExecutionScope) async throws -> SubagentTurnOutcome {
        try Task.checkCancellation()
        prompts.append(prompt)
        if prompts.count > 1 {
            return .completed(text: "redirected", usage: .init(inputTokens: 2, outputTokens: 1))
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation {
                if Task.isCancelled { $0.resume(returning: .interrupted); return }
                firstContinuation = $0
                started.continuation.yield(())
                started.continuation.finish()
            }
        } onCancel: {
            Task { await self.interrupt(reason: "Task cancelled") }
        }
    }

    func waitUntilStarted() async throws {
        for await _ in started.stream { return }
        throw CancellationError()
    }

    func interrupt(reason: String) async {
        interruptReasons.append(reason)
        firstContinuation?.resume(returning: .interrupted)
        firstContinuation = nil
    }
}

private actor SubagentTestGate {
    private let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.continuation.yield(())
            started.continuation.finish()
        }
    }
    func waitUntilHeld() async throws {
        for await _ in started.stream { return }
        throw CancellationError()
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor RecordingGroupResponder: GroupAgentResponder {
    private(set) var order: [String] = []
    let outputs: [String]
    init(outputs: [String]) { self.outputs = outputs }
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        order.append(agent.name)
        return outputs
    }
}

private actor GroupMessageRecorder {
    private(set) var messages: [RoomMessage] = []
    func append(_ message: RoomMessage) { messages.append(message) }
}

private actor BlockingGroupResponder: GroupAgentResponder {
    private var continuation: CheckedContinuation<[String], Never>?
    private let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        await withTaskCancellationHandler {
            await withCheckedContinuation {
                if Task.isCancelled { $0.resume(returning: []); return }
                continuation = $0
                started.continuation.yield(())
                started.continuation.finish()
            }
        } onCancel: {
            Task { await self.release([]) }
        }
    }
    func waitUntilStarted() async throws {
        for await _ in started.stream { return }
        throw CancellationError()
    }
    func release(_ output: [String]) {
        continuation?.resume(returning: output)
        continuation = nil
    }
}

private struct FailingGroupResponder: GroupAgentResponder {
    struct Failure: Error, Equatable {}
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        throw Failure()
    }
}

@Suite("Agents and groups")
struct AgentTests {
    private func sandbox() throws -> (URL, AgentService) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (root, try AgentService(storeURL: root.appending(path: "agents.json")))
    }

    @Test func profileCRUDCloneArchiveAndRestart() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try await service.create(name: "Researcher", summary: "find facts", providerID: "openai", modelID: "gpt")
        let clone = try await service.clone(id: first.id)
        #expect(clone.id != first.id)
        #expect(clone.name == "Researcher copy")
        try await service.archive(id: first.id)
        #expect(await service.list().map(\.id) == [clone.id])
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.list(includeArchived: true).count == 2)
    }

    @Test func staleAgentServiceCannotOverwriteAnotherInstanceAndCanRetry() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await first.create(name: "Original")
        let second = try AgentService(storeURL: root.appending(path: "agents.json"))
        let added = try await first.create(name: "Added elsewhere")
        var stale = original
        stale.summary = "Stale edit"
        await #expect(throws: AgentServiceError.concurrentUpdate) { try await second.update(stale) }
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.list().map(\.id) == [original.id, added.id])
        #expect(await reopened.profile(id: original.id)?.summary == "")
        let fresh = try #require(await second.profile(id: original.id))
        var retried = fresh; retried.summary = "Retried edit"
        try await second.update(retried)
        let final = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await final.list().count == 2)
        #expect(await final.profile(id: original.id)?.summary == "Retried edit")
    }

    @Test func concurrentAgentCreatesDoNotLoseEitherWriter() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "agents.json")
        let second = try AgentService(storeURL: url)
        let one = Task { try await first.create(name: "One") }
        let two = Task { try await second.create(name: "Two") }
        let results = await [one.result, two.result]
        #expect(results.filter { if case .success = $0 { true } else { false } }.count == 1)
        #expect(results.filter { if case .failure(let error) = $0 { error as? AgentServiceError == .concurrentUpdate } else { false } }.count == 1)
        if case .failure = results[0] { _ = try await first.create(name: "One") }
        if case .failure = results[1] { _ = try await second.create(name: "Two") }
        let reopened = try AgentService(storeURL: url)
        #expect(Set(await reopened.list().map(\.name)) == ["One", "Two"])
    }

    @Test func externalEditAndRestoreRevokesObservedPersonaAfterConflict() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await first.create(name: "Original", instructions: "initial")
        let second = try AgentService(storeURL: root.appending(path: "agents.json"))
        let lease = try await second.captureGroupMemberIdentity(original)
        var edited = original; edited.instructions = "temporary"
        try await first.update(edited)
        try await first.update(original)
        await #expect(throws: AgentServiceError.concurrentUpdate) { _ = try await second.create(name: "Conflict") }
        #expect(!lease.isActive)
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.list().map(\.name) == ["Original"])
    }

    @Test(arguments: ["instructions", "model", "archive"])
    func externalPersonaChangeAndRestoreRevokesOriginalTurnLease(mode: String) async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await first.create(name: "Original", instructions: "Initial")
        let second = try AgentService(storeURL: root.appending(path: "agents.json"))
        let lease = try await first.captureDirectTurnIdentity(original)
        var edited = original
        switch mode {
        case "instructions": edited.instructions = "Changed"; try await second.update(edited); try await second.update(original)
        case "model": edited.modelID = "other"; try await second.update(edited); try await second.update(original)
        default: try await second.archive(id: original.id); try await second.restore(id: original.id)
        }
        #expect(!lease.isActive)
        #expect(throws: CancellationError.self) { try lease.check() }
        var wrote = false
        #expect(throws: CancellationError.self) { try lease.commit { wrote = true } }
        #expect(!wrote)
        await #expect(throws: CancellationError.self) { _ = try await first.captureDirectTurnIdentity(original) }
    }

    @Test func externalPublicEditRevokesQueuedIdentityButNotAdmittedTurn() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await first.create(name: "Original", summary: "Before")
        let second = try AgentService(storeURL: root.appending(path: "agents.json"))
        let queued = try await first.captureGroupMemberIdentity(original)
        let admitted = try await first.captureDirectTurnIdentity(original)
        var edited = original; edited.name = "Changed"; edited.summary = "After"
        try await second.update(edited); try await second.update(original)
        #expect(!queued.isActive)
        #expect(admitted.isActive)
        try admitted.check()
    }

    @Test func unrelatedExternalEditsDoNotRevokePersonaLease() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await first.create(name: "Original")
        let second = try AgentService(storeURL: root.appending(path: "agents.json"))
        let lease = try await first.captureDirectTurnIdentity(original)
        _ = try await second.create(name: "Unrelated")
        try await second.setPresence(id: original.id, status: .running)
        #expect(lease.isActive)
        try lease.check()
    }

    @Test func legacyPersonaRevisionIsCreatedBeforeAnEditCanBeRestored() async throws {
        let (root, seed) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try await seed.create(name: "Original", instructions: "Initial")
        let file = root.appending(path: "agents.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "personaRevisions")
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        let first = try AgentService(storeURL: file), second = try AgentService(storeURL: file)
        let lease = try await first.captureDirectTurnIdentity(original)
        var changed = original; changed.instructions = "Changed"
        try await second.update(changed); try await second.update(original)
        #expect(!lease.isActive)
        #expect(throws: CancellationError.self) { try lease.check() }
    }

    @Test func malformedPersonaRevisionsCannotValidateALegacyLease() async throws {
        let (root, seed) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await seed.create(name: "Original")
        let file = root.appending(path: "agents.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "personaRevisions")
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        let legacy = try AgentService(storeURL: file), lease = try await legacy.captureDirectTurnIdentity(profile)
        json["personaRevisions"] = [profile.id.uuidString, [:]] as [Any]
        let corrupt = try JSONSerialization.data(withJSONObject: json)
        try corrupt.write(to: file, options: .atomic)
        #expect(!lease.isActive)
        #expect(throws: CancellationError.self) { try lease.check() }
        #expect(throws: (any Error).self) { try AgentService(storeURL: file) }
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func personaCommitHoldsItsStoreLockAgainstAnotherProcess(withStore: Bool) async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let queued = try await agents.captureGroupMemberIdentity(profile)
        let turn = try await agents.captureDirectTurnIdentity(profile)
        let combined = try queued.inheriting(turn)
        let marker = root.appending(path: "other-acquired"), lock = root.appending(path: ".agents.json.lock")
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'a+') as lock:
            sys.stdout.write('R'); sys.stdout.flush()
            fcntl.flock(lock, fcntl.LOCK_EX)
            open(sys.argv[2], 'w').close()
        sys.stdout.write('D'); sys.stdout.flush()
        """, lock.path, marker.path]
        process.standardOutput = output
        var completed = false
        defer { if !completed && process.isRunning { process.terminate() } }
        let checkLock = {
            try process.run()
            try? output.fileHandleForWriting.close()
            #expect(try readProcessSignal(output) == Data("R".utf8))
            Thread.sleep(forTimeInterval: 0.2)
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
        if withStore { try combined.commitHoldingStore(root.appending(path: "agents.json"), checkLock) }
        else { try combined.commit(checkLock) }
        #expect(try readProcessSignal(output) == Data("D".utf8))
        completed = true
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: [false, true])
    func groupPublicationUsesOriginalPersonaAcrossInstances(changesPersona: Bool) async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker", instructions: "Original")
        let other = try AgentService(storeURL: root.appending(path: "agents.json"))
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [profile.id])
        _ = try await groups.postUserMessage("Work", groupID: group.id)
        let response = try? await groups.run(groupID: group.id,
            responder: CrossInstancePersonaResponder(other: other, changesPersona: changesPersona))
        let messages = await groups.messages(groupID: group.id)
        #expect(messages.contains { $0.text == "CROSS_INSTANCE_RESPONSE" } == !changesPersona)
        if changesPersona { #expect(response?.isEmpty ?? true) }
        let reopened = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        #expect(await reopened.messages(groupID: group.id).contains { $0.text == "CROSS_INSTANCE_RESPONSE" } == !changesPersona)
    }

    @Test(arguments: ["persona", "public", "archived", "unrelated"])
    func groupUserPostHoldsOriginalRosterThroughCommit(mode: String) async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let first = try await agents.create(name: "First", instructions: "Original")
        let second = try await agents.create(name: "Second")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [first.id, second.id])
        if mode == "archived" { try await agents.archive(id: first.id) }
        let snapshot = await agents.list(includeArchived: true)
        let lease = try await agents.captureGroupRosterIdentity(memberIDs: group.memberIDs, expectedProfiles: snapshot)
        let other = try AgentService(storeURL: root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else if mode == "archived" { try await other.restore(id: first.id) }
        else {
            var changed = first
            if mode == "public" { changed.name = "Temporary name" } else { changed.instructions = "Temporary instructions" }
            try await other.update(changed); try await other.update(first)
        }
        if mode == "unrelated" {
            _ = try await groups.postUserMessage("Review", groupID: group.id, executionLease: lease)
        } else {
            await #expect(throws: CancellationError.self) {
                _ = try await groups.postUserMessage("Review", groupID: group.id, executionLease: lease)
            }
        }
        #expect(await groups.messages(groupID: group.id).count == (mode == "unrelated" ? 1 : 0))
        let reopened = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        #expect(await reopened.messages(groupID: group.id).count == (mode == "unrelated" ? 1 : 0))
    }

    @Test func agentWritesWaitForAnotherProcessAndObserveItsCommit() async throws {
        let (root, first) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await first.create(name: "Original")
        let file = root.appending(path: "agents.json")
        let second = try AgentService(storeURL: file)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, json, sys, uuid
        with open(sys.argv[1], 'a+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('1'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
            with open(sys.argv[2]) as source: data = json.load(source)
            data['agents'][0]['summary'] = 'External change'
            data['storeRevision'] = str(uuid.uuid4()).upper()
            with open(sys.argv[2], 'w') as destination: json.dump(data, destination)
        sys.stdout.write('2'); sys.stdout.flush()
        """, root.appending(path: ".agents.json.lock").path, file.path]
        process.standardInput = input; process.standardOutput = output
        try process.run()
        try? output.fileHandleForWriting.close()
        var completed = false
        defer {
            try? input.fileHandleForWriting.close()
            if !completed && process.isRunning { process.terminate() }
        }
        #expect(try readProcessSignal(output) == Data("1".utf8))
        let writer = Task { try await second.create(name: "Pending") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("Pending"))
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try readProcessSignal(output) == Data("2".utf8))
        completed = true
        await #expect(throws: AgentServiceError.concurrentUpdate) { _ = try await writer.value }
        let reopened = try AgentService(storeURL: file)
        #expect(await reopened.list().map(\.summary) == ["External change"])
    }

    @Test func legacyAgentStoreAcquiresRevisionOnFirstCommit() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await service.create(name: "Legacy")
        let file = root.appending(path: "agents.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "storeRevision")
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        let first = try AgentService(storeURL: file)
        let second = try AgentService(storeURL: file)
        var changed = profile; changed.summary = "Migrated"
        try await first.update(changed)
        let migrated = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(UUID(uuidString: try #require(migrated["storeRevision"] as? String)) != nil)
        await #expect(throws: AgentServiceError.concurrentUpdate) { _ = try await second.create(name: "Old") }
        #expect(await second.profile(id: profile.id)?.summary == "Migrated")
    }

    @Test func corruptedExternalAgentStoreIsNeverOverwrittenByAStaleInstance() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try await service.create(name: "Original")
        let file = root.appending(path: "agents.json")
        let corrupted = Data("{ broken".utf8)
        try corrupted.write(to: file, options: .atomic)
        await #expect(throws: (any Error).self) { _ = try await service.create(name: "Must not replace") }
        #expect(try Data(contentsOf: file) == corrupted)
        #expect(await service.list().map(\.name) == ["Original"])
    }

    @Test func stateSnapshotsAreAtomicallySeededAndPublishPersistedMutations() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let stream = await service.snapshots()
        var iterator = stream.makeAsyncIterator()

        let initial = try #require(await iterator.next())
        #expect(initial.revision == 0)
        #expect(initial.agents.isEmpty)
        #expect(initial.subagents.isEmpty)

        let profile = try await service.create(name: "Observer")
        let created = try #require(await iterator.next())
        #expect(created.revision == 1)
        #expect(created.agents.map(\.id) == [profile.id])

        try await service.setPresence(id: profile.id, status: .running)
        let running = try #require(await iterator.next())
        #expect(running.revision == 2)
        #expect(running.agents.first?.status == .running)
    }

    @Test func profileEditRestoreAndBackwardDecode() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        var profile = try await service.create(name: "Writer", summary: "old", providerID: "openai", modelID: "gpt-old")
        profile.name = "  Editor  "; profile.title = "Lead"; profile.summary = "new"
        profile.instructions = "Be exact"; profile.providerID = "anthropic"; profile.modelID = "claude"
        try await service.update(profile)
        let edited = try #require(await service.profile(id: profile.id))
        #expect(edited.name == "Editor")
        #expect(edited.title == "Lead" && edited.summary == "new" && edited.instructions == "Be exact")
        #expect(edited.providerID == "anthropic" && edited.modelID == "claude")
        try await service.archive(id: profile.id)
        #expect(await service.profile(id: profile.id)?.status == .offline)
        try await service.restore(id: profile.id)
        #expect(await service.profile(id: profile.id)?.archivedAt == nil)
        #expect(await service.profile(id: profile.id)?.status == .idle)

        let legacy = "{\"id\":\"\(UUID().uuidString)\",\"name\":\"Legacy\"}".data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AgentProfile.self, from: legacy)
        #expect(decoded.summary.isEmpty && decoded.instructions.isEmpty && decoded.title.isEmpty)
        #expect(decoded.providerID == "fake" && decoded.modelID == "fake-stream")
        #expect(decoded.status == .idle && decoded.unreadCount == 0 && decoded.avatar == nil)
    }

    @Test func avatarNormalizesToPNGAndRejectsUnsafeReferencesAndLimits() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "source.png")
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 800,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemPurple.setFill(); NSBezierPath(rect: NSRect(x: 0, y: 0, width: 1200, height: 800)).fill()
        NSGraphicsContext.restoreGraphicsState()
        try rep.representation(using: .png, properties: [:])!.write(to: source)
        let store = AgentAvatarStore(rootURL: root.appending(path: "cas"))
        let avatar = try store.importImage(at: source, crop: .init(focusX: 0.25, focusY: 0.75, zoom: 2), shape: .hexagon)
        let stored = try #require(store.imageURL(for: avatar))
        let output = try #require(NSImage(contentsOf: stored))
        #expect(output.size.width == 256 && output.size.height == 256)
        #expect(stored.pathExtension == "png" && avatar.shape == .hexagon)
        #expect(store.imageURL(for: .image(hash: String(repeating: "a", count: 64), relativePath: "../escape.png")) == nil)
        #expect(store.imageURL(for: .image(hash: String(repeating: "a", count: 64), relativePath: "aa/\(String(repeating: "b", count: 64)).png")) == nil)
        #expect(throws: AgentAvatarStoreError.invalidCrop) {
            try store.importImage(at: source, crop: .init(zoom: 5.1))
        }
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: stored.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: stored.deletingLastPathComponent(), withDestinationURL: outside)
        #expect(throws: AgentAvatarStoreError.unsafePath) {
            try store.importImage(at: source, crop: .init(focusX: 0.25, focusY: 0.75, zoom: 2), shape: .hexagon)
        }
        let oversized = root.appending(path: "oversized.bin")
        FileManager.default.createFile(atPath: oversized.path, contents: Data(count: AgentAvatarStore.maximumInputBytes))
        #expect(throws: AgentAvatarStoreError.fileTooLarge) {
            try store.importImage(at: oversized, crop: .init())
        }
    }

    @Test func rosterAndOrgChartAreDeterministic() {
        let rootID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let childID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let archivedID = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let root = AgentProfile(id: rootID, name: "Root", unreadCount: 1)
        let child = AgentProfile(id: childID, name: "Child", unreadCount: 4)
        let archived = AgentProfile(id: archivedID, name: "Old", archivedAt: Date())
        let sections = AgentRosterSection.build(profiles: [archived, root, child], pinnedIDs: [rootID])
        #expect(sections.map(\.id) == [.pinned, .active, .archived])
        #expect(sections[0].agents.map(\.id) == [rootID])
        let record = SubagentRecord(parentRunID: UUID(), parentToolCallID: "x", agentID: childID,
                                    title: "Child work", depth: 1, parentAgentID: rootID)
        let first = AgentOrgChartLayout.make(profiles: [child, root], tasks: [.init(record: record)])
        let second = AgentOrgChartLayout.make(profiles: [root, child], tasks: [.init(record: record)])
        #expect(first == second)
        #expect(first.edges == [.init(parentID: rootID, childID: childID)])
        #expect(first.nodes.first(where: { $0.id == rootID })?.level == 0)
        #expect(first.nodes.first(where: { $0.id == childID })?.level == 1)
    }

    @Test func typedAsyncRuntimesCannotMasqueradeAsAnotherTaskKind() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents)
        await #expect(throws: AgentServiceError.invalidSubagent) {
            _ = try await service.launch(
                .init(agentID: profile.id, title: "Cloud", prompt: "work", parentToolCallID: "c", depth: 1, taskKind: .cloud),
                parentRunID: UUID(), parentScope: .init(), runtime: TypedImmediateRuntime(.shell)
            )
        }
        let id = try await service.launch(
            .init(agentID: profile.id, title: "Shell", prompt: "work", parentToolCallID: "s", depth: 1, taskKind: .shell),
            parentRunID: UUID(), parentScope: .init(), runtime: TypedImmediateRuntime(.shell)
        )
        await service.drain()
        #expect(await service.status(id)?.taskKind == .shell)
        #expect(await service.status(id)?.status == .succeeded)
    }

    @Test func messengerIsIdempotentPriorityOrderedAndAtMostOnce() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try await service.create(name: "A"), b = try await service.create(name: "B")
        let messenger = try AgentMessenger(service: service, storeURL: root.appending(path: "messages.json"))
        let normal = AgentMessage(senderID: a.id, recipientID: b.id, text: "normal")
        let priority = AgentMessage(senderID: a.id, recipientID: b.id, text: "priority", priority: .priority)
        try await messenger.send(normal); try await messenger.send(priority)
        #expect(try await messenger.dequeue(recipientID: b.id)?.id == priority.id)
        #expect(try await messenger.dequeue(recipientID: b.id)?.id == normal.id)
        #expect(try await messenger.dequeue(recipientID: b.id) == nil)
        await #expect(throws: AgentServiceError.self) { try await messenger.send(normal) }
        await #expect(throws: AgentServiceError.self) { try await messenger.send(.init(senderID: a.id, recipientID: a.id, text: "self")) }
    }

    @Test func groupCapsRoundRobinAllPassAndReactionToggle() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try await service.create(name: "A"), b = try await service.create(name: "B")
        let groups = try GroupService(agents: service, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Pair", memberIDs: [a.id, b.id])
        _ = try await groups.postUserMessage("start", groupID: group.id)
        let firstRun = try await groups.run(groupID: group.id, responder: EchoResponder(passNames: ["B"]))
        #expect(firstRun.count == 1)
        let secondRun = try await groups.run(groupID: group.id, responder: EchoResponder(passNames: ["A", "B"]))
        #expect(secondRun.isEmpty)
        let target = firstRun[0]
        #expect(try await groups.toggleReaction(messageID: target.id, actorID: b.id, emoji: "👍"))
        #expect(try await groups.toggleReaction(messageID: target.id, actorID: b.id, emoji: "👍") == false)
        await #expect(throws: AgentServiceError.self) { _ = try await groups.create(name: "Dup", memberIDs: [a.id, a.id]) }
    }

    @Test(.timeLimit(.minutes(1))) func groupMentionsBoundariesRotationCapsAndEpochStop() async throws {
        let (root, service) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try await service.create(name: "Alpha Agent")
        let beta = try await service.create(name: "Beta")
        let members = [alpha, beta]
        #expect(GroupService.mentionHandles(for: alpha.name) == ["alpha agent", "alphaagent", "alpha"])
        #expect(GroupService.parseMentions(in: "hi @AlphaAgent, @all", members: members).everyone)
        #expect(GroupService.parseMentions(in: "hi @AlphaAgent, @all", members: members).memberIDs == [alpha.id])
        #expect(GroupService.parseMentions(in: "mail@alphax", members: members).memberIDs.isEmpty)
        #expect(GroupService.isPass("(PASS)."))

        let groups = try GroupService(agents: service, storeURL: root.appending(path: "groups-advanced.json"))
        let group = try await groups.create(name: "Pair", memberIDs: [alpha.id, beta.id])
        _ = try await groups.postUserMessage("@alpha please", groupID: group.id)
        let mentionedResponder = RecordingGroupResponder(outputs: ["one", "two", "ignored"])
        let mentioned = try await groups.run(groupID: group.id, responder: mentionedResponder)
        #expect(mentioned.count == 2)
        #expect(await mentionedResponder.order == ["Alpha Agent"])

        _ = try await groups.postUserMessage("@everyone continue", groupID: group.id)
        let cappedResponder = RecordingGroupResponder(outputs: ["one", "two", "ignored"])
        let capped = try await groups.run(groupID: group.id, responder: cappedResponder)
        #expect(capped.count == 4)
        // Alpha sees Beta's new contribution, but repeating the same text does
        // not publish it again or keep the group alive.
        #expect(await cappedResponder.order == ["Alpha Agent", "Beta", "Alpha Agent"])

        _ = try await groups.postUserMessage("late", groupID: group.id)
        let blocker = BlockingGroupResponder()
        let running = Task { try await groups.run(groupID: group.id, responder: blocker) }
        defer { running.cancel() }
        try await blocker.waitUntilStarted()
        await groups.stop(groupID: group.id)
        await blocker.release(["must not publish"])
        #expect(try await running.value.isEmpty)
        #expect(await groups.messages(groupID: group.id).last?.text == "late")
    }

    @Test func groupSurfacesFailureWhenNoMemberCanRespond() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let member = try await agents.create(name: "Broken")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups-failure.json"))
        let group = try await groups.create(name: "Failure", memberIDs: [member.id])
        _ = try await groups.postUserMessage("hello", groupID: group.id)

        await #expect(throws: FailingGroupResponder.Failure.self) {
            _ = try await groups.run(groupID: group.id, responder: FailingGroupResponder())
        }
    }

    @Test func groupPublishesEachMessageBeforeTheRunCompletes() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let member = try await agents.create(name: "Live")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups-live.json"))
        let group = try await groups.create(name: "Live", memberIDs: [member.id])
        _ = try await groups.postUserMessage("hello", groupID: group.id)
        let recorder = GroupMessageRecorder()

        let result = try await groups.run(groupID: group.id, responder: EchoResponder(passNames: []), onMessage: { message in
            await recorder.append(message)
        })

        #expect(await recorder.messages == result)
        #expect(result.isEmpty == false)
    }

    @Test func subagentCompletesAndCreatesAcknowledgableWake() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents)
        let parent = UUID()
        let id = try await service.launch(
            .init(agentID: profile.id, title: "Task", prompt: "work", parentToolCallID: "call-1", depth: 1),
            parentRunID: parent,
            parentScope: .init(),
            runtime: ImmediateSubagentRuntime()
        )
        await service.drain()
        #expect(await service.status(id)?.status == .succeeded)
        #expect(await service.status(id)?.usage == .init(inputTokens: 3, outputTokens: 2))
        let wakes = await agents.pendingWakes(parentRunID: parent)
        #expect(wakes.count == 1)
        #expect(wakes[0].workID == id)
        #expect(wakes[0].result == "done")
        try await agents.acknowledgeWake(id: wakes[0].id)
        #expect(await agents.pendingWakes(parentRunID: parent).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func subagentSteerInterruptsAndContinuesWhileCancelIsTerminal() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents)
        let parent = UUID()
        let runtime = InterruptibleSubagentRuntime()
        let id = try await service.launch(
            .init(agentID: profile.id, title: "Task", prompt: "start", parentToolCallID: "call-1", depth: 1),
            parentRunID: parent,
            parentScope: .init(),
            runtime: runtime
        )
        do {
            try await runtime.waitUntilStarted()
            try await service.steer(id, message: "change course")
        } catch {
            await service.cancelAll(); await service.drain()
            throw error
        }
        await service.drain()
        #expect(await service.status(id)?.status == .succeeded)
        #expect(await runtime.prompts.count == 2)
        #expect(await runtime.prompts.last?.contains("change course") == true)

        let cancelRuntime = InterruptibleSubagentRuntime()
        let cancelledID = try await service.launch(
            .init(agentID: profile.id, title: "Stop", prompt: "wait", parentToolCallID: "call-2", depth: 1),
            parentRunID: parent,
            parentScope: .init(),
            runtime: cancelRuntime
        )
        do { try await cancelRuntime.waitUntilStarted() }
        catch {
            await service.cancelAll(); await service.drain()
            throw error
        }
        await service.cancel(cancelledID)
        await service.drain()
        #expect(await service.status(cancelledID)?.status == .cancelled)
        #expect(await agents.pendingWakes(parentRunID: parent).allSatisfy { $0.workID != cancelledID })
    }

    @Test(.timeLimit(.minutes(1))) func queuedSubagentStartsAfterAnUnrelatedExternalWrite() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), scheduler = AgentExecutionScheduler()
        let gate = SubagentTestGate()
        let blocking = Task { try await scheduler.withExclusiveAccess(agentID: profile.id) { await gate.hold() } }
        try await gate.waitUntilHeld()
        let service = SubagentService(agents: agents, scheduler: scheduler), parent = UUID()
        let id = try await service.launch(.init(agentID: profile.id, title: "Queued", prompt: "work",
                                                parentToolCallID: "queued", depth: 1),
                                          parentRunID: parent, parentScope: .init(), runtime: ImmediateSubagentRuntime())
        let other = try AgentService(storeURL: root.appending(path: "agents.json"))
        _ = try await other.create(name: "Other")
        await gate.release(); _ = try await blocking.value; await service.drain()
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.subagent(id: id)?.status == .succeeded)
        #expect(await reopened.pendingWakes(parentRunID: parent).first?.result == "done")
    }

    @Test(.timeLimit(.minutes(1))) func steeringSurvivesAnUnrelatedExternalWrite() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), service = SubagentService(agents: agents)
        let runtime = InterruptibleSubagentRuntime()
        let id = try await service.launch(.init(agentID: profile.id, title: "Work", prompt: "start",
                                                parentToolCallID: "call", depth: 1),
                                          parentRunID: UUID(), parentScope: .init(), runtime: runtime)
        try await runtime.waitUntilStarted()
        let other = try AgentService(storeURL: root.appending(path: "agents.json"))
        _ = try await other.create(name: "Other")
        do { try await service.steer(id, message: "change course") }
        catch { Issue.record("Steering failed after unrelated edit: \(error)"); await service.cancel(id) }
        await service.drain()
        #expect(await runtime.prompts.count == 2)
        #expect(await runtime.prompts.last?.contains("change course") == true)
        #expect(await service.status(id)?.status == .succeeded)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedSteeringIsNeverDeliveredLater() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), service = SubagentService(agents: agents)
        let runtime = InterruptibleSubagentRuntime()
        let id = try await service.launch(.init(agentID: profile.id, title: "Work", prompt: "start",
                                                parentToolCallID: "call", depth: 1),
                                          parentRunID: UUID(), parentScope: .init(), runtime: runtime)
        try await runtime.waitUntilStarted()
        let file = root.appending(path: "agents.json"), backup = root.appending(path: "backup.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await service.steer(id, message: "must not arrive") }
        try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: backup, to: file)
        await runtime.interrupt(reason: "Fixture ended")
        await service.drain()
        #expect(await runtime.prompts.count == 1)
        #expect(await service.status(id)?.status == .interrupted)
    }

    @Test(.timeLimit(.minutes(1))) func simultaneousSubagentLaunchesRespectParentLimit() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), service = SubagentService(agents: agents), parent = UUID()
        let successes = await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for n in 0..<16 {
                group.addTask {
                    try? await service.launch(.init(agentID: profile.id, title: "Work", prompt: "start",
                                                    parentToolCallID: "\(n)", depth: 1),
                                              parentRunID: parent, parentScope: .init(), runtime: InterruptibleSubagentRuntime())
                }
            }
            var ids: [UUID] = []
            for await id in group { if let id { ids.append(id) } }
            return ids
        }
        #expect(successes.count == 2)
        #expect(await agents.subagents(parentRunID: parent).filter { $0.status == .queued || $0.status == .running || $0.status == .awaitingInput }.count == 2)
        await service.cancelAll(); await service.drain()
    }

    @Test(.timeLimit(.minutes(1))) func separateServicesShareSubagentParentLimit() async throws {
        let (root, original) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await original.create(name: "Worker"), parent = UUID()
        let url = root.appending(path: "agents.json")
        let services = try (0..<4).map { _ in SubagentService(agents: try AgentService(storeURL: url)) }
        let successes = await withTaskGroup(of: UUID?.self, returning: [UUID].self) { group in
            for (index, service) in services.enumerated() {
                group.addTask {
                    try? await service.launch(.init(agentID: profile.id, title: "Work", prompt: "start",
                                                    parentToolCallID: "\(index)", depth: 1),
                                              parentRunID: parent, parentScope: .init(), runtime: InterruptibleSubagentRuntime())
                }
            }
            var ids: [UUID] = []
            for await id in group { if let id { ids.append(id) } }
            return ids
        }
        #expect(successes.count == 2)
        let reopened = try AgentService(storeURL: url)
        #expect(await reopened.subagents(parentRunID: parent).filter { $0.status == .queued || $0.status == .running || $0.status == .awaitingInput }.count == 2)
        for service in services { await service.cancelAll() }
        for service in services { await service.drain() }
    }

    @Test func subagentRejectsCycleScopeEscalationAndParentConcurrencyOverflow() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let service = SubagentService(agents: agents)
        let parent = UUID()
        let parentScope = SubagentExecutionScope(allowedToolNames: ["read"])
        await #expect(throws: AgentServiceError.cycleDetected) {
            _ = try await service.launch(
                .init(agentID: profile.id, title: "Cycle", prompt: "x", parentToolCallID: "c", depth: 1, ancestorAgentIDs: [profile.id]),
                parentRunID: parent, parentScope: parentScope, runtime: ImmediateSubagentRuntime()
            )
        }
        await #expect(throws: AgentServiceError.scopeEscalation) {
            _ = try await service.launch(
                .init(agentID: profile.id, title: "Escalate", prompt: "x", parentToolCallID: "e", depth: 1, scope: .init(allowedToolNames: ["write"])),
                parentRunID: parent, parentScope: parentScope, runtime: ImmediateSubagentRuntime()
            )
        }
        let firstRuntime = InterruptibleSubagentRuntime(), secondRuntime = InterruptibleSubagentRuntime()
        let first = try await service.launch(
            .init(agentID: profile.id, title: "One", prompt: "x", parentToolCallID: "1", depth: 1),
            parentRunID: parent, parentScope: parentScope, runtime: firstRuntime
        )
        let second = try await service.launch(
            .init(agentID: profile.id, title: "Two", prompt: "x", parentToolCallID: "2", depth: 1),
            parentRunID: parent, parentScope: parentScope, runtime: secondRuntime
        )
        await #expect(throws: AgentServiceError.concurrencyLimit) {
            _ = try await service.launch(
                .init(agentID: profile.id, title: "Three", prompt: "x", parentToolCallID: "3", depth: 1),
                parentRunID: parent, parentScope: parentScope, runtime: ImmediateSubagentRuntime()
            )
        }
        await service.cancel(first); await service.cancel(second); await service.drain()
    }

    @Test(arguments: [AgentRunStatus.queued, .running, .awaitingInput])
    func anotherInstanceDoesNotInterruptLiveSubagent(status: AgentRunStatus) async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), parent = UUID()
        let record = SubagentRecord(parentRunID: parent, parentToolCallID: "call", agentID: profile.id,
                                    title: "Live", status: status, depth: 1)
        try await agents.registerSubagent(record)
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.subagent(id: record.id)?.status == status)
        #expect(await reopened.pendingWakes(parentRunID: parent).isEmpty)
        await #expect(throws: AgentServiceError.invalidSubagent) {
            try await reopened.settleSubagent(id: record.id, status: .succeeded, result: "Foreign", usage: .init())
        }
        try await agents.settleSubagent(id: record.id, status: .succeeded, result: "Done", usage: .init())
        let completed = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await completed.subagent(id: record.id)?.status == .succeeded)
        #expect(await completed.pendingWakes(parentRunID: parent).first?.result == "Done")
    }

    @Test func recoveryWaitsForAnIndependentSubagentProcessToExit() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), parent = UUID()
        let record = SubagentRecord(parentRunID: parent, parentToolCallID: "call", agentID: profile.id,
                                    title: "External owner", status: .awaitingInput, depth: 1)
        try await agents.registerSubagent(record)
        let owner = UUID(), file = root.appending(path: "agents.json")
        let marker = root.appending(path: ".agents.json.subagents").appending(path: "\(owner.uuidString).lock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('1'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('2'); sys.stdout.flush()
        """, marker.path]
        process.standardInput = input; process.standardOutput = output
        try process.run()
        try? output.fileHandleForWriting.close()
        var completed = false
        defer {
            try? input.fileHandleForWriting.close()
            if !completed && process.isRunning { process.terminate() }
        }
        #expect(try readProcessSignal(output) == Data("1".utf8))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var owners = try #require(json["subagentOwners"] as? [String])
        #expect(owners.count == 2)
        owners[1] = owner.uuidString; json["subagentOwners"] = owners; json["storeRevision"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        let whileLive = try AgentService(storeURL: file)
        #expect(await whileLive.subagent(id: record.id)?.status == .awaitingInput)
        #expect(await whileLive.pendingWakes(parentRunID: parent).isEmpty)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try readProcessSignal(output) == Data("2".utf8))
        try await waitForProcessExit(process.processIdentifier)
        completed = true
        let afterExit = try AgentService(storeURL: file)
        #expect(await afterExit.subagent(id: record.id)?.status == .interrupted)
        #expect(await afterExit.pendingWakes(parentRunID: parent).count == 1)
    }

    @Test func malformedSubagentOwnerMapDoesNotRewriteState() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker")
        let record = SubagentRecord(parentRunID: UUID(), parentToolCallID: "call", agentID: profile.id,
                                    title: "Live", status: .running, depth: 1)
        try await agents.registerSubagent(record)
        let file = root.appending(path: "agents.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["subagentOwners"] = [UUID().uuidString, UUID().uuidString]
        let corrupt = try JSONSerialization.data(withJSONObject: json)
        try corrupt.write(to: file, options: .atomic)
        #expect(throws: AgentServiceError.invalidSubagent) { try AgentService(storeURL: file) }
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func subagentCompletionSurvivesUnrelatedConcurrentAgentEdit() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), parent = UUID()
        let url = root.appending(path: "agents.json")
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { _, _ in
            let other = try AgentService(storeURL: url)
            _ = try await other.create(name: "Other")
            return .completed(text: "Done", usage: .init())
        }, interruption: { _ in })
        let service = SubagentService(agents: agents)
        let id = try await service.launch(.init(agentID: profile.id, title: "Work", prompt: "Do work",
                                                parentToolCallID: "call", depth: 1),
                                          parentRunID: parent, parentScope: .init(), runtime: runtime)
        await service.drain()
        let reopened = try AgentService(storeURL: url)
        #expect(await reopened.subagent(id: id)?.status == .succeeded)
        #expect(await reopened.pendingWakes(parentRunID: parent).first?.result == "Done")
        #expect(Set(await reopened.list().map(\.name)) == ["Worker", "Other"])
    }

    @Test func failedSubagentSettlementCanRecoverWhileServiceRemainsAlive() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), parent = UUID()
        let url = root.appending(path: "agents.json"), backup = root.appending(path: "backup.json")
        let runtime = AgentAsyncTaskRuntimeAdapter(taskKind: .subagent, operation: { _, _ in
            try FileManager.default.moveItem(at: url, to: backup)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return .completed(text: "Done", usage: .init())
        }, interruption: { _ in })
        let service = SubagentService(agents: agents)
        let id = try await service.launch(.init(agentID: profile.id, title: "Work", prompt: "Do work",
                                                parentToolCallID: "call", depth: 1),
                                          parentRunID: parent, parentScope: .init(), runtime: runtime)
        await service.drain()
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: backup, to: url)
        let recovered = try AgentService(storeURL: url)
        #expect(await recovered.subagent(id: id)?.status == .interrupted)
        #expect(await recovered.pendingWakes(parentRunID: parent).count == 1)
        withExtendedLifetime(service) {}
    }

    @Test func legacyAwaitingSubagentIsRecoveredWithoutAnOwner() async throws {
        let (root, agents) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let profile = try await agents.create(name: "Worker"), parent = UUID()
        let record = SubagentRecord(parentRunID: parent, parentToolCallID: "call", agentID: profile.id,
                                    title: "Legacy", status: .awaitingInput, depth: 1)
        try await agents.registerSubagent(record)
        let file = root.appending(path: "agents.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json.removeValue(forKey: "subagentOwners")
        try JSONSerialization.data(withJSONObject: json).write(to: file, options: .atomic)
        let reopened = try AgentService(storeURL: file)
        #expect(await reopened.subagent(id: record.id)?.status == .interrupted)
        #expect(await reopened.pendingWakes(parentRunID: parent).count == 1)
    }

    @Test func restartRecoversOrphanedRunAndWake() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = UUID()
        func saveOrphan() async throws -> UUID {
            let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
            let profile = try await agents.create(name: "Worker")
            let record = SubagentRecord(parentRunID: parent, parentToolCallID: "call", agentID: profile.id, title: "Orphan", status: .running, depth: 1)
            try await agents.registerSubagent(record)
            return record.id
        }
        let recordID = try await saveOrphan()
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        #expect(await reopened.subagent(id: recordID)?.status == .interrupted)
        let wakes = await reopened.pendingWakes(parentRunID: parent)
        #expect(wakes.count == 1)
        #expect(wakes[0].status == .interrupted)
    }
}
