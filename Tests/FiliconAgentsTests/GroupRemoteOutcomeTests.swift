import Foundation
import Testing
import FiliconAgents
import FiliconDomain

private actor InterruptedGroupResponder: GroupAgentResponder {
    let unknown: Bool
    private(set) var started = false
    init(unknown: Bool) { self.unknown = unknown }
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        started = true
        do { try await Task.sleep(for: .seconds(60)) }
        catch {
            if unknown { throw ToolRemoteOutcomeUnknown() }
            throw CancellationError()
        }
        throw CancellationError()
    }
    func respond(agent: AgentProfile, history: [RoomMessage],
                 onTools: @escaping @Sendable ([RoomToolActivity]) async throws -> Void) async throws -> [String] {
        try await onTools([.init(id: "synthetic-tool", name: "remote")])
        return try await respond(agent: agent, history: history)
    }
}

private actor UnknownOutcomeGroupResponder: GroupAgentResponder {
    private(set) var calls = 0
    func respond(agent: AgentProfile, history: [RoomMessage]) async throws -> [String] {
        calls += 1
        throw ToolRemoteOutcomeUnknown()
    }
}

@Test(.timeLimit(.minutes(1)))
func unknownRemoteOutcomeStopsGroupBeforeAnotherMemberRuns() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "filicon-group-unknown-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
    let first = try await agents.create(name: "First"), second = try await agents.create(name: "Second")
    let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
    let group = try await groups.create(name: "Synthetic", memberIDs: [first.id, second.id])
    _ = try await groups.postUserMessage("@everyone check", groupID: group.id)
    let responder = UnknownOutcomeGroupResponder()
    await #expect(throws: ToolRemoteOutcomeUnknown.self) { _ = try await groups.run(groupID: group.id, responder: responder) }
    #expect(await responder.calls == 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
func stoppingGroupPreservesAnUnknownRemoteOutcome(unknown: Bool, corruptStore: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "filicon-group-outcome-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
    let agent = try await agents.create(name: "Synthetic member")
    let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
    let group = try await groups.create(name: "Synthetic group", memberIDs: [agent.id])
    _ = try await groups.postUserMessage("Synthetic message", groupID: group.id)
    let responder = InterruptedGroupResponder(unknown: unknown)
    let task = Task { try await groups.run(groupID: group.id, responder: responder) }
    defer { task.cancel() }
    for _ in 0..<500 {
        if await responder.started { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(await responder.started)
    if corruptStore {
        let store = root.appending(path: "groups.json")
        try FileManager.default.moveItem(at: store, to: root.appending(path: "groups-backup.json"))
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false)
    }
    await groups.stop(groupID: group.id)
    do {
        let result = try await task.value
        #expect(!unknown && !corruptStore)
        #expect(result.isEmpty)
    } catch {
        if unknown {
            let outcome = try #require(error as? ToolRemoteOutcomeUnknown)
            #expect(outcome.finalStateUnsaved == corruptStore)
        } else { #expect(corruptStore && !(error is ToolRemoteOutcomeUnknown)) }
    }
    let messages = await groups.messages(groupID: group.id)
    #expect(messages.contains { $0.text == "Synthetic message" })
    #expect(!messages.contains { $0.text == "must not publish" })
}
