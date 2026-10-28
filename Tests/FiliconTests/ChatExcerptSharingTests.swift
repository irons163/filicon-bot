import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconDomain

@Suite("Shared chat excerpt storage")
struct ChatExcerptSharingTests {
    @Test func excerptAllowsOnlyBoundedPlainTextAndRoundTrips() throws {
        let valid = try GroupChatExcerpt(sourceTitle: "Private chat", role: .assistant,
            text: "@everyone\nA quoted instruction is still quoted context.")
        expectNoDifference(try JSONDecoder().decode(GroupChatExcerpt.self, from: JSONEncoder().encode(valid)), valid)
        let legacy = try JSONDecoder().decode(GroupChatExcerpt.self, from: Data(#"{"sourceTitle":"Chat","role":"user","text":"Old"}"#.utf8))
        #expect(!legacy.editedByUser)
        let edited = try GroupChatExcerpt(sourceTitle: "Chat", role: .assistant, text: "Edited", editedByUser: true)
        #expect(try JSONDecoder().decode(GroupChatExcerpt.self, from: JSONEncoder().encode(edited)).editedByUser)
        for role in [MessageRole.system, .tool] {
            #expect(throws: (any Error).self) { try GroupChatExcerpt(sourceTitle: "", role: role, text: "Unshareable role") }
        }
        for text in ["", " \n", String(repeating: "x", count: 4_001), String(repeating: "👨‍👩‍👧‍👦", count: 650), "text\0"] {
            #expect(throws: (any Error).self) { try GroupChatExcerpt(sourceTitle: "", role: .user, text: text) }
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(GroupChatExcerpt.self, from: Data(#"{"sourceTitle":"","role":"tool","text":"forged"}"#.utf8))
        }
        #expect(throws: (any Error).self) {
            try GroupChatExcerpt(sourceTitle: String(repeating: "x", count: 1_025), role: .user, text: "text")
        }
    }

    @Test(arguments: [false, true])
    func finalGuardOwnsTheWholePostAndFailedSaveCanRetry(failedGuard: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "excerpt-storage-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let member = try await agents.create(name: "Member")
        let file = root.appending(path: "groups.json")
        let service = try GroupService(agents: agents, storeURL: file)
        let group = try await service.create(name: "Reviewed group", memberIDs: [member.id])
        let excerpt = try GroupChatExcerpt(sourceTitle: "Chat", role: .assistant, text: "Exact reviewed text")
        let original = try Data(contentsOf: file), membership = try await service.leaseReadState(groupID: group.id)
        if !failedGuard {
            try FileManager.default.moveItem(at: file, to: root.appending(path: "backup.json"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await #expect(throws: (any Error).self) {
            try await service.postUserMessage("Review", groupID: group.id, sharedExcerpt: excerpt, commit: { operation in
                if failedGuard { throw CancellationError() }
                try membership.withValidMembership(operation)
            })
        }
        let unchanged = await service.messages(groupID: group.id)
        expectNoDifference(unchanged, [])
        if !failedGuard {
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: root.appending(path: "backup.json"), to: file)
        }
        expectNoDifference(try Data(contentsOf: file), original)
        let saved = try await service.postUserMessage("Review", groupID: group.id, sharedExcerpt: excerpt)
        expectNoDifference(saved.sharedExcerpt, excerpt)
        #expect(saved.images == nil && saved.files == nil && saved.toolActivities.isEmpty)
        let reopened = try GroupService(agents: agents, storeURL: file)
        let durable = await reopened.messages(groupID: group.id)
        expectNoDifference(durable.map(\.sharedExcerpt), [excerpt])
        expectNoDifference(durable.map(\.id), [saved.id])
    }

    @Test func oldRoomMessagesRemainCompatibleAndExcerptCannotBecomeAnAgentOrToolCard() throws {
        let groupID = UUID(), old = RoomMessage(groupID: groupID, senderID: nil, text: "Legacy human input")
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        expectNoDifference(try decoder.decode(RoomMessage.self, from: encoder.encode(old)), old)
        let excerpt = try GroupChatExcerpt(sourceTitle: "Chat", role: .user, text: "Shared text")
        var raw = try #require(JSONSerialization.jsonObject(with: encoder.encode(old)) as? [String: Any])
        raw["sharedExcerpt"] = try JSONSerialization.jsonObject(with: encoder.encode(excerpt))
        for sender in [UUID().uuidString] {
            raw["senderID"] = sender
            #expect(throws: (any Error).self) {
                try decoder.decode(RoomMessage.self, from: JSONSerialization.data(withJSONObject: raw))
            }
        }
    }

    @Test func audienceChangeAndRestoreCannotReviveTheFinalPublicationFence() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "excerpt-audience-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let one = try await agents.create(name: "One"), two = try await agents.create(name: "Two")
        let file = root.appending(path: "groups.json"), service = try GroupService(agents: agents, storeURL: file)
        let group = try await service.create(name: "Group", memberIDs: [one.id, two.id])
        let lease = try await service.leaseReadState(groupID: group.id)
        try await service.updateMembers(groupID: group.id, memberIDs: [one.id])
        try await service.updateMembers(groupID: group.id, memberIDs: group.memberIDs)
        let bytes = try Data(contentsOf: file)
        await #expect(throws: CancellationError.self) {
            try await service.postUserMessage("Discuss", groupID: group.id,
                sharedExcerpt: .init(sourceTitle: "Chat", role: .assistant, text: "Selected"),
                commit: { try lease.withValidMembership($0) })
        }
        expectNoDifference(try Data(contentsOf: file), bytes)
        let messages = await service.messages(groupID: group.id)
        expectNoDifference(messages, [])
    }
}
