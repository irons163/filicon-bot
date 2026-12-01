import Foundation
import Testing
import FiliconDomain
import FiliconAppServices
import FiliconPersistence

@Suite("ConversationStore paged app integration")
struct ConversationPagingIntegrationTests {
    @Test func sidebarPreviewUsesTheLatestMessageBeforeHistoryLoads() async throws {
        let root = TestScratch.directory.appending(path: "FiliconSidebarPreview-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let reply = ChatMessage(role: .assistant, text: "Latest\nreply", createdAt: Date(timeIntervalSince1970: 42))
        let conversation = Conversation(messages: [.init(role: .user, text: "Earlier"), reply])
        let empty = Conversation()
        try await store.save([conversation, empty])

        let page = try await store.conversationPage()
        #expect(page.items.allSatisfy { $0.messages.isEmpty })
        let preview = try #require(page.previews[conversation.id])
        #expect(preview.text == "Latest reply")
        #expect(preview.date == reply.createdAt)
        #expect(page.previews[empty.id] == nil)
    }

    @Test(arguments: ["unbound", "rebound", "hidden"])
    func ownershipExpectationRejectsConcurrentChanges(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "FiliconOwnershipCAS-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let peer = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var original = Conversation(title: "Original", messages: [.init(role: .user, text: "Earlier")])
        original.agentBinding = .init(accountID: "local", agentID: UUID())
        try await first.save([original])
        var stale = try #require(try await first.conversation(id: original.id))
        let expected = ConversationOwnershipExpectation.present(binding: stale.agentBinding, hiddenAt: stale.hiddenAt)
        var changed = try #require(try await peer.conversation(id: original.id))
        switch mode {
        case "unbound": changed.agentBinding = nil
        case "rebound": changed.agentBinding = .init(accountID: "local", agentID: UUID())
        default: changed.hiddenAt = Date()
        }
        try await peer.upsert(changed, replacingLoadedMessageIDs: Set(changed.messages.map(\.id)), historyComplete: true)
        let committed = try #require(try await peer.conversation(id: original.id))
        stale.messages.append(.init(role: .user, text: "Must not persist"))
        await #expect(throws: PersistenceError.conversationOwnershipChanged) {
            try await first.upsert(stale, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true,
                                   expectedOwnership: expected)
        }
        let after = try #require(try await first.conversation(id: original.id))
        #expect(after.agentBinding == committed.agentBinding)
        #expect(after.hiddenAt == committed.hiddenAt)
        #expect(after.messages.map(\.text) == ["Earlier"])
    }

    @Test func ownershipExpectationPermitsLocalChangeAndProtectsNewConversation() async throws {
        let root = TestScratch.directory.appending(path: "FiliconOwnershipNew-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var conversation = Conversation(title: "New")
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true, expectedOwnership: .absent)
        conversation.agentBinding = .init(accountID: "local", agentID: UUID())
        try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true,
                               expectedOwnership: .present(binding: nil, hiddenAt: nil))
        let saved = try #require(try await store.conversation(id: conversation.id))
        #expect(saved.agentBinding == conversation.agentBinding)
        await #expect(throws: PersistenceError.conversationOwnershipChanged) {
            try await store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true, expectedOwnership: .absent)
        }
    }

    @Test func stalePagedSavePreservesOrdinalsWithConcurrentMessages() async throws {
        let root = TestScratch.directory.appending(path: "FiliconMergeAnchors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let second = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = Conversation(title: "Original", messages: [
            .init(role: .user, text: "old-0"), .init(role: .assistant, text: "old-1"),
            .init(role: .assistant, text: "remote-middle"), .init(role: .user, text: "old-2")
        ])
        try await first.save([original])
        var stale = try #require(try await first.conversation(id: original.id))
        stale.messages = [stale.messages[1], stale.messages[3]]
        let loaded = Set(stale.messages.map(\.id))
        let local = ChatMessage(role: .user, text: "local-new")
        stale.messages.append(local)
        var remote = try #require(try await second.conversation(id: original.id))
        let tail = ChatMessage(role: .assistant, text: "remote-tail")
        remote.messages.append(tail)
        try await second.upsert(remote, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
        try await first.upsert(stale, replacingLoadedMessageIDs: loaded, historyComplete: false)
        let saved = try #require(try await first.conversation(id: original.id))
        #expect(saved.messages.map(\.text) == ["old-0", "old-1", "remote-middle", "old-2", "remote-tail", "local-new"])
    }

    @Test func staleSaveDoesNotMoveACommittedPromptAheadOfExistingHistory() async throws {
        let root = TestScratch.directory.appending(path: "FiliconMergePrompt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let second = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = Conversation(title: "Original", messages: [.init(role: .user, text: "Earlier")])
        try await first.save([original])
        var stale = try #require(try await first.conversation(id: original.id))
        let captured = try #require(try await second.conversationWithIncarnation(id: original.id))
        let prompt = ChatMessage(role: .assistant, text: "Server prompt example")
        let appended = try await second.appendReviewedPrompt([prompt], to: captured.conversation, recreationToken: captured.recreationToken)
        stale.title = "Edited title"
        stale.messages.append(.init(role: .user, text: "Later local message"))
        try await first.upsert(stale, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
        let saved = try #require(try await first.conversation(id: original.id))
        #expect(saved.title == "Edited title")
        #expect(saved.messages.map(\.text) == ["Earlier", "Server prompt example", "Later local message"])
        #expect(saved.messages.prefix(2).map(\.shortAddress) == appended.messages.map(\.shortAddress))
        #expect(saved.messageAddressReservations[original.messages[0].id.uuidString] == appended.messages[0].shortAddress)
    }

    @Test(arguments: [false, true]) func staleNewMessageCannotReuseAnUnseenPromptAddress(removed: Bool) async throws {
        let root = TestScratch.directory.appending(path: "FiliconMergePromptAddress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let second = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = Conversation(title: "Original", messages: [.init(role: .user, text: "Earlier")])
        try await first.save([original])
        var stale = try #require(try await first.conversation(id: original.id))
        let captured = try #require(try await second.conversationWithIncarnation(id: original.id))
        let prompt = ChatMessage(role: .user, text: "Server prompt")
        let appended = try await second.appendReviewedPrompt([prompt], to: captured.conversation, recreationToken: captured.recreationToken)
        if removed {
            var deleted = appended
            deleted.messages.removeLast()
            try await second.upsert(deleted, replacingLoadedMessageIDs: Set(appended.messages.map(\.id)), historyComplete: true)
        }
        stale.messages.append(.init(role: .user, text: "Concurrent local message"))
        DirectMessageAddressing.assignMissing(in: &stale)
        #expect(stale.messages.last?.shortAddress == appended.messages.last?.shortAddress)
        await #expect(throws: PersistenceError.messageAddressConflict) {
            try await first.upsert(stale, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
        }
        let saved = try #require(try await first.conversation(id: original.id))
        #expect(saved.messages.map(\.text) == (removed ? ["Earlier"] : ["Earlier", "Server prompt"]))
        #expect(Set(saved.messages.compactMap(\.shortAddress)).count == saved.messages.count)
        #expect(saved.messageAddressReservations[prompt.id.uuidString] == appended.messages.last?.shortAddress)
    }

    @Test func metadataBootstrapAndMessageWindowsStayBounded() async throws {
        let root = TestScratch.directory
            .appending(path: "FiliconPaging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let large = Conversation(
            title: "Large",
            messages: (0..<250).map { ChatMessage(role: .user, text: "m\($0)") },
            updatedAt: Date(timeIntervalSince1970: 2)
        )
        let other = Conversation(title: "Other", updatedAt: Date(timeIntervalSince1970: 1))
        try await store.save([large, other])

        let metadata = try await store.conversationPage(limit: 1)
        #expect(metadata.items.count == 1)
        #expect(metadata.items[0].id == large.id)
        #expect(metadata.items[0].messages.isEmpty)
        let metadataContinuation = try #require(metadata.continuation)
        let remaining = try await store.conversationPage(after: metadataContinuation, limit: 1)
        #expect(remaining.items.map(\.id) == [other.id])

        let newest = try await store.messagePage(conversationID: large.id, limit: 100)
        #expect(newest.items.count == 100)
        #expect(newest.items.first?.text == "m150")
        #expect(newest.items.last?.text == "m249")
        #expect(newest.continuation != nil)
    }

    @Test func partialWindowUpsertPreservesUnseenRowsAndPropagatesLoadedDeletion() async throws {
        let root = TestScratch.directory
            .appending(path: "FiliconPagedWrite-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = Conversation(
            title: "Before",
            messages: (0..<150).map { ChatMessage(role: .user, text: "m\($0)") }
        )
        let neverLoadedByApp = Conversation(
            title: "Unseen conversation",
            messages: [.init(role: .user, text: "must survive")]
        )
        try await store.save([original, neverLoadedByApp])
        let page = try await store.messagePage(conversationID: original.id, limit: 100)
        let deletedID = try #require(page.items.first?.id)

        var partial = original
        partial.title = "After"
        partial.messages = Array(page.items.dropFirst())
        let loadedIDs = Set(page.items.map(\.id))
        try await store.upsert(partial, replacingLoadedMessageIDs: loadedIDs, historyComplete: false)

        let stored = try #require(try await store.conversation(id: original.id))
        #expect(stored.title == "After")
        #expect(stored.messages.count == 149)
        #expect(!stored.messages.contains(where: { $0.id == deletedID }))
        #expect(stored.messages.first?.text == "m0")
        #expect(stored.messages.last?.text == "m149")
        let untouched = try #require(try await store.conversation(id: neverLoadedByApp.id))
        #expect(untouched.messages.map(\.text) == ["must survive"])
    }
}
