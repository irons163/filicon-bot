import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconDomain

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

    @Test(arguments: ["image", "document"])
    func branchMarksOmittedMediaWhileLiveTextOmitsItsMetadata(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-fork-media-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let file = root.appending(path: "groups.json"), service = try GroupService(agents: agents, storeURL: file)
        let group = try await service.create(name: "Source", memberIDs: [member.id])
        let media = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "PRIVATE_MEDIA_NAME",
            mimeType: kind == "image" ? "image/png" : "text/plain", byteCount: 1,
            kind: kind == "image" ? .image : .document, createdAt: Date())
        let selected: RoomMessage
        if kind == "image" { selected = try await service.postUserMessage("Review this", groupID: group.id, images: [media]) }
        else {
            let message = RoomMessage(groupID: group.id, senderID: member.id, text: "Review this", files: [media])
            try await service.recordDelegatedMessage(message)
            selected = try #require(await service.messages(groupID: group.id).first { $0.id == message.id })
        }
        let context = try await service.forkContext(groupID: group.id, through: selected.id)
        expectNoDifference(context.entries.map(\.text), ["Review this"])
        let serialized = try JSONEncoder().encode(context)
        let object = try #require(JSONSerialization.jsonObject(with: serialized) as? [String: Any])
        let entry = try #require((object["entries"] as? [[String: Any]])?.first)
        #expect(entry["omittedMedia"] as? Bool == true)
        #expect(!String(decoding: serialized, as: UTF8.self).contains("PRIVATE_MEDIA_NAME"))
        let live = try #require(try await service.latestTextContext(groupID: group.id, memberID: member.id))
        let durable = try #require(try await service.latestDurableTextContext(groupID: group.id, memberID: member.id, expectedMemberIDs: [member.id]))
        expectNoDifference(live.entries.map(\.text), context.entries.map(\.text))
        #expect(live.entries.allSatisfy { !$0.omittedMedia })
        expectNoDifference(durable, live)
        let branch = try await service.fork(source: group, name: "New", context: context, commit: { try $0() })
        let reopened = try GroupService(agents: agents, storeURL: file)
        let saved = try #require(await reopened.list().first { $0.id == branch.id }?.forkContext)
        expectNoDifference(saved, context)
        let inheritedLive = try #require(try await reopened.latestTextContext(groupID: branch.id, memberID: member.id))
        #expect(inheritedLive.entries.allSatisfy { !$0.omittedMedia })
        expectNoDifference(inheritedLive.entries.map(\.text), context.entries.map(\.text))
    }

    @Test func liveTextLimitIsIndependentOfWhetherSourceMessagesHadMedia() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-live-media-budget-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let service = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let plain = try await service.create(name: "Source", memberIDs: [member.id])
        let image = try await service.create(name: "Source", memberIDs: [member.id])
        let media = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "PRIVATE_MEDIA_NAME",
            mimeType: "image/png", byteCount: 1, kind: .image, createdAt: Date())
        let size = try #require((3_800...4_000).reversed().first { length in
            guard let entry = try? GroupChatExcerpt(sourceTitle: "", role: .user, text: String(repeating: "x", count: length)),
                  let context = try? GroupForkContext(sourceGroupName: "Source", entries: Array(repeating: entry, count: 16), omittedMessageCount: 0),
                  let data = try? JSONEncoder().encode(context) else { return false }
            return data.count <= 64_000 && data.count > 63_800
        })
        for _ in 0..<16 {
            _ = try await service.postUserMessage(String(repeating: "x", count: size), groupID: plain.id)
            _ = try await service.postUserMessage(String(repeating: "x", count: size), groupID: image.id, images: [media])
        }
        let a = try #require(try await service.latestTextContext(groupID: plain.id, memberID: member.id))
        let b = try #require(try await service.latestTextContext(groupID: image.id, memberID: member.id))
        expectNoDifference(a, b)
        expectNoDifference(a.entries.count, 16)
        #expect(try JSONEncoder().encode(b).count <= 64_000)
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
        let legacyExcerpt = try JSONDecoder().decode(GroupChatExcerpt.self,
            from: Data(#"{"sourceTitle":"Member","role":"assistant","text":"Legacy"}"#.utf8))
        #expect(!legacyExcerpt.omittedMedia)
        #expect(!String(decoding: try JSONEncoder().encode(legacyExcerpt), as: UTF8.self).contains("omittedMedia"))
        let legacy = AgentGroup(name: "Legacy", memberIDs: [UUID()])
        expectNoDifference(try JSONDecoder().decode(AgentGroup.self, from: JSONEncoder().encode(legacy)), legacy)
    }
}
