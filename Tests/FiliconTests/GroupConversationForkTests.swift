import Foundation
import Testing
import CustomDump
import FiliconAgents

@Suite("Independent group discussion branches")
struct GroupConversationForkTests {
    private func durable(_ messages: [RoomMessage]) throws -> [RoomMessage] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode([RoomMessage].self, from: encoder.encode(messages))
    }
    @Test func boundedCanonicalContextAndAtomicNewRoomSurviveReopening() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-fork-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Engineer")
        let file = root.appending(path: "groups.json"), service = try GroupService(agents: agents, storeURL: file)
        let source = try await service.create(name: "Original", summary: "Same public goal", memberIDs: [member.id])
        var anchor: UUID?
        for i in 0..<45 {
            anchor = try await service.postUserMessage("History \(i) @everyone", groupID: source.id).id
        }
        _ = try await service.postUserMessage("LATER_NOT_COPIED", groupID: source.id)
        let history = await service.messages(groupID: source.id), before = try Data(contentsOf: file)
        let context = try await service.forkContext(groupID: source.id, through: try #require(anchor))
        expectNoDifference(context.entries.map(\.text), (5..<45).map { "History \($0) @everyone" })
        expectNoDifference(context.omittedMessageCount, 5)
        expectNoDifference(try Data(contentsOf: file), before)
        let fork = try await service.fork(source: source, name: "New branch", context: context, commit: { try $0() })
        #expect(fork.id != source.id && fork.nextSpeakerOffset == 0)
        expectNoDifference(fork.memberIDs, source.memberIDs)
        let forkMessages = await service.messages(groupID: fork.id), unchanged = await service.messages(groupID: source.id)
        expectNoDifference(forkMessages, []); expectNoDifference(unchanged, history)
        let reopened = try GroupService(agents: agents, storeURL: file)
        let durableGroup = await reopened.list().first { $0.id == fork.id }
        expectNoDifference(durableGroup?.forkContext, context)
        let newInput = try await reopened.postUserMessage("Continue the new task", groupID: fork.id)
        let secondContext = try await reopened.forkContext(groupID: fork.id, through: newInput.id)
        #expect(secondContext.entries.last?.text == "Continue the new task")
        #expect(secondContext.entries.count == 40 && secondContext.omittedMessageCount == 6)
        let oldHistory = await reopened.messages(groupID: source.id)
        expectNoDifference(oldHistory, try durable(history))
    }

    @Test(arguments: [false, true])
    func failedCreationLeavesNoHalfCreatedRoomAndCanBeReviewedAgain(storageFailure: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-fork-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let file = root.appending(path: "groups.json"), service = try GroupService(agents: agents, storeURL: file)
        let source = try await service.create(name: "Original", memberIDs: [member.id])
        let anchor = try await service.postUserMessage("Selected", groupID: source.id)
        let context = try await service.forkContext(groupID: source.id, through: anchor.id)
        let before = try Data(contentsOf: file)
        if storageFailure {
            try FileManager.default.moveItem(at: file, to: root.appending(path: "backup.json"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await #expect(throws: (any Error).self) {
            try await service.fork(source: source, name: "New branch", context: context, commit: {
                if !storageFailure { throw CancellationError() }; try $0()
            })
        }
        let groups = await service.list()
        expectNoDifference(groups, [source])
        if storageFailure {
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: root.appending(path: "backup.json"), to: file)
        }
        expectNoDifference(try Data(contentsOf: file), before)
        let saved = try await service.fork(source: source, name: "Retry", context: context, commit: { try $0() })
        #expect(saved.id != source.id)
    }

    @Test func storedForkContextRejectsInvalidOrExcessivePayloads() throws {
        let entry = try GroupChatExcerpt(sourceTitle: "Member", role: .assistant, text: String(repeating: "x", count: 4_000))
        for count in [0, 41] {
            #expect(throws: (any Error).self) {
                try GroupForkContext(sourceGroupName: "Source", entries: Array(repeating: entry, count: count), omittedMessageCount: 0)
            }
        }
        #expect(throws: (any Error).self) {
            try GroupForkContext(sourceGroupName: "Source", entries: Array(repeating: entry, count: 20), omittedMessageCount: 0)
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(GroupForkContext.self, from: Data(#"{"sourceGroupName":"Source","entries":[],"omittedMessageCount":-1}"#.utf8))
        }
        let legacy = AgentGroup(name: "Legacy", memberIDs: [UUID()])
        expectNoDifference(try JSONDecoder().decode(AgentGroup.self, from: JSONEncoder().encode(legacy)), legacy)
    }
}
