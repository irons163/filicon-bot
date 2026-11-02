import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconDomain
import FiliconAppServices
import FiliconProviderKit
import FiliconPersistence
import FiliconVoice
import CSQLite
@testable import Filicon

private struct ThreadWindowProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "thread-window-fixture", displayName: "Thread window fixture", requiresAPIKey: false, supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .document]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textDelta("Fixture answer"))
            continuation.yield(.completed(.stop)); continuation.finish()
        }
    }
}

private struct ThreadWindowHost: View {
    @ObservedObject var model: AppModel
    let id: UUID
    var body: some View {
        if let chat = model.conversations.first(where: { $0.id == id }) {
            ChatDetailView(conversation: chat).environmentObject(model)
        }
    }
}

@Suite("Direct thread projection and panel", .serialized, .timeLimit(.minutes(1)))
@MainActor struct DirectThreadPanelTests {
    private func row(_ text: String, id: UUID = UUID(), reply: UUID? = nil, branched: Bool = false) -> ChatMessage {
        .init(id: id, role: .user, text: text, replyToMessageID: reply, branched: branched)
    }

    @Test func branchProjectionExcludesOrdinaryBrokenDuplicateAndCyclicEdges() {
        let root = row("Root"), unrelated = row("Other")
        let ordinary = row("Ordinary reply", reply: root.id)
        let first = row("First", reply: root.id, branched: true)
        let nested = row("Nested", reply: first.id, branched: true)
        let other = row("Other branch", reply: unrelated.id, branched: true)
        let missing = row("Missing", reply: UUID(), branched: true)
        let cyclicID = UUID(), nextID = UUID()
        let cyclic = row("Cycle A", id: cyclicID, reply: nextID, branched: true)
        let cycleNext = row("Cycle B", id: nextID, reply: cyclicID, branched: true)
        let duplicateID = UUID()
        let duplicateA = row("Duplicate A", id: duplicateID, reply: root.id, branched: true)
        let duplicateB = row("Duplicate B", id: duplicateID, reply: root.id, branched: true)
        let ambiguous = row("Ambiguous parent", reply: duplicateID, branched: true)
        let invalidRoot = ChatMessage(role: .system, text: "System only")
        let invalidChild = row("Invalid root", reply: invalidRoot.id, branched: true)
        let projection = DirectThreadProjection(messages: [root, ordinary, first, unrelated, nested, other, missing, cyclic, cycleNext, duplicateA, duplicateB, ambiguous, invalidRoot, invalidChild])
        expectNoDifference(projection.replies(to: root.id).map(\.id), [first.id, nested.id])
        expectNoDifference(projection.replies(to: unrelated.id).map(\.id), [other.id])
        expectNoDifference(projection.root(containing: nested.id), root.id)
        for id in [ordinary.id, missing.id, cyclic.id, cycleNext.id, duplicateID, ambiguous.id, invalidChild.id] {
            #expect(projection.root(containing: id) == nil)
        }
    }

    @Test func fullBranchCountsOverlayUnsavedChangesAndRejectInvalidGraphs() {
        let root = row("Root"), other = row("Other")
        let first = row("First", reply: root.id, branched: true)
        let nested = row("Nested", reply: first.id, branched: true)
        let deleted = row("Deleted", reply: root.id, branched: true)
        let changed = row("Changed", reply: UUID(), branched: true)
        let new = row("New", reply: first.id, branched: true)
        let cycleA = UUID(), cycleB = UUID(), duplicate = UUID()
        let edges: [MessageBranchEdge] = [
            .init(id: first.id, parentID: root.id), .init(id: nested.id, parentID: first.id),
            .init(id: deleted.id, parentID: root.id), .init(id: changed.id, parentID: root.id),
            .init(id: cycleA, parentID: cycleB), .init(id: cycleB, parentID: cycleA),
            .init(id: duplicate, parentID: root.id), .init(id: duplicate, parentID: root.id),
            .init(id: UUID(), parentID: duplicate), .init(id: UUID(), parentID: other.id)
        ]
        let loadedIDs: Set<UUID> = [root.id, other.id, deleted.id, changed.id]
        let counts = DirectThreadProjection.completeReplyCounts(messages: [root, other, changed, new], loadedIDs: loadedIDs, edges: edges)
        expectNoDifference(counts[root.id], 3)
        expectNoDifference(counts[other.id], 1)
        #expect(counts.values.reduce(0, +) == 4)
        #expect(DirectThreadProjection.candidateRoot(containing: nested.id, messages: [], loadedIDs: [], edges: edges) == root.id)
        #expect(DirectThreadProjection.candidateRoot(containing: nested.id, messages: [], loadedIDs: [root.id], edges: edges) == nil)
        #expect(DirectThreadProjection.candidateRoot(containing: cycleA, messages: [], loadedIDs: [], edges: edges) == nil)
        let duplicateRoot = row("Duplicate root", id: root.id)
        let ambiguous = DirectThreadProjection.completeReplyCounts(messages: [root, duplicateRoot], loadedIDs: [root.id], edges: edges)
        #expect(ambiguous[root.id] == nil)
        var streamedRoot = root
        streamedRoot.text += " streamed text"
        #expect(DirectThreadProjection.countInputs(messages: [root]) == DirectThreadProjection.countInputs(messages: [streamedRoot]))
        streamedRoot.text = " \n "
        #expect(DirectThreadProjection.countInputs(messages: [root]) != DirectThreadProjection.countInputs(messages: [streamedRoot]))
    }

    @Test func completeCountsIncludeUnloadedBranchesWithoutLoadingTheirMessages() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-full-count-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Visible root")
        var parent = root.id
        let old = (0..<150).map { index in
            let value = row("Earlier branch \(index)", reply: parent, branched: true)
            parent = value.id
            return value
        }
        let latest = row("Visible branch", reply: parent, branched: true)
        let chat = Conversation(messages: old + [root, latest] + (0..<70).map { row("Ordinary \($0)") })
        let unrelatedRoot = row("Other chat"), unrelatedBranch = row("Other branch", reply: root.id, branched: true)
        let unrelated = Conversation(messages: [unrelatedRoot, unrelatedBranch], updatedAt: chat.updatedAt.addingTimeInterval(-1))
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat, unrelated])
        let edges = try await store.messageBranchEdges(conversationID: chat.id)
        #expect(edges.count == 151 && !edges.contains { $0.id == unrelatedBranch.id })
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.selection == chat.id && model.selectedConversationHasOlderMessages)
        let loaded = try #require(model.selectedConversation)
        #expect(loaded.messages.count == 100 && loaded.messages.contains { $0.id == root.id })
        #expect(DirectThreadProjection(messages: loaded.messages).replies(to: root.id).isEmpty)
        expectNoDifference(model.directThreadReplyCounts(for: loaded)[root.id], 151)
        #expect(model.directThreadNeedsFullHistory(for: loaded, rootID: root.id))
        let ci = try #require(model.conversations.firstIndex { $0.id == chat.id })
        model.conversations[ci].messages.removeAll { $0.id == latest.id }
        expectNoDifference(model.directThreadReplyCounts(for: try #require(model.selectedConversation))[root.id], 150)
        model.conversations[ci].messages.append(latest)
        let unsaved = row("Unsaved branch", reply: root.id, branched: true)
        model.conversations[ci].messages.append(unsaved)
        expectNoDifference(model.directThreadReplyCounts(for: try #require(model.selectedConversation))[root.id], 152)
        model.draft = "Unsent draft"
        await model.loadOlderMessages()
        #expect(model.selectedConversationHasOlderMessages)
        expectNoDifference(model.directThreadReplyCounts(for: try #require(model.selectedConversation))[root.id], 152)
        try await model.loadAllMessages(for: chat.id)
        #expect(!model.selectedConversationHasOlderMessages)
        let complete = try #require(model.selectedConversation)
        #expect(DirectThreadProjection(messages: complete.messages).replies(to: root.id).count == 152)
        #expect(complete.messages.contains { $0.id == unsaved.id })
        #expect(model.draft == "Unsent draft")
    }

    @Test func completeLoadedThreadDoesNotRequireOlderUnrelatedHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-count-loaded-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), reply = row("Reply", reply: root.id, branched: true)
        let chat = Conversation(messages: (0..<150).map { row("Unrelated \($0)") } + [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let loaded = try #require(model.selectedConversation)
        #expect(model.selectedConversationHasOlderMessages)
        expectNoDifference(model.directThreadReplyCounts(for: loaded)[root.id], 1)
        #expect(!model.directThreadNeedsFullHistory(for: loaded, rootID: root.id))
    }

    @Test(arguments: [false, true])
    func reopeningThreadLoadsNewExternalRepliesWithoutDiscardingLocalChanges(paged: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-external-refresh-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), existing = row("Existing", reply: root.id, branched: true)
        let chat = Conversation(messages: (0..<(paged ? 120 : 0)).map { row("Earlier \($0)") } + [root, existing])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let ci = try #require(model.conversations.firstIndex { $0.id == chat.id })
        let existingIndex = try #require(model.conversations[ci].messages.firstIndex { $0.id == existing.id })
        model.conversations[ci].messages[existingIndex].text = "Local edit"
        let unsaved = row("Local unsaved", reply: root.id, branched: true)
        model.conversations[ci].messages.append(unsaved)
        model.draft = "Keep draft"
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        let incoming = row("External reply", reply: existing.id, branched: true)
        external.messages.append(incoming)
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        let current = try #require(model.selectedConversation)
        #expect(current.messages.contains { $0.id == incoming.id })
        #expect(current.messages.first { $0.id == existing.id }?.text == "Local edit")
        #expect(current.messages.contains { $0 == unsaved })
        #expect(model.draft == "Keep draft")
        #expect(model.selectedConversationHasOlderMessages == paged)
    }

    @Test func reopeningThreadDoesNotMergeAnUnsafeExternalSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-external-unsafe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), reply = row("Reply", reply: root.id, branched: true)
        let chat = Conversation(messages: [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        model.draft = "Keep draft"
        let before = try #require(model.selectedConversation)
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        external.messages.removeAll { $0.id == root.id }
        external.messages.append(row("External reply", reply: root.id, branched: true))
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        expectNoDifference(model.selectedConversation?.messages, before.messages)
        #expect(model.draft == "Keep draft")
        #expect(!model.selectedConversationHasOlderMessages)
    }

    @Test func reopeningThreadMergesExternalRepliesAndOtherNewMessagesTogether() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-external-mixed-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), previous = row("Previous", reply: root.id, branched: true)
        let chat = Conversation(messages: [root, previous])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let index = try #require(model.conversations.firstIndex { $0.id == chat.id })
        model.conversations[index].messages[1].text = "Local edit"
        let unsaved = row("Local unsaved", reply: root.id, branched: true)
        model.conversations[index].messages.append(unsaved)
        model.draft = "Keep draft"
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        let unrelated = row("New main message"), incoming = row("New thread reply", reply: root.id, branched: true)
        external.messages.append(contentsOf: [unrelated, incoming])
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        let current = try #require(model.selectedConversation)
        expectNoDifference(current.messages.map(\.id), [root.id, previous.id, unrelated.id, incoming.id, unsaved.id])
        #expect(current.messages[1].text == "Local edit")
        #expect(model.draft == "Keep draft" && !model.selectedConversationHasOlderMessages)
    }

    @Test func invalidExternalMessageDoesNotPartiallyRefreshACompleteWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-invalid-external-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), reply = row("Reply", reply: root.id, branched: true)
        let chat = Conversation(messages: [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let before = try #require(model.selectedConversation)
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        let damaged = row("Damaged new message"), incoming = row("New reply", reply: root.id, branched: true)
        external.messages.append(contentsOf: [damaged, incoming])
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(directory.appending(path: "conversations.sqlite3").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, "UPDATE messages SET attachments_json='{' WHERE id='\(damaged.id.uuidString)'", nil, nil, nil) == SQLITE_OK)
        await #expect(throws: (any Error).self) {
            try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        }
        expectNoDifference(model.selectedConversation?.messages, before.messages)
    }

    @Test func followingThreadAppliesExternalReplyChangesOnlyWhenLocallyUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-external-edits-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), edited = row("Old text", reply: root.id, branched: true)
        let deleted = row("Will be deleted", reply: root.id, branched: true)
        let conflict = row("Shared original", reply: root.id, branched: true)
        let deletedConflict = row("Locally edited before external deletion", reply: root.id, branched: true)
        var actionable = row("Failed reply", reply: root.id, branched: true)
        actionable.deliveryStatus = .failed
        let chat = Conversation(messages: [root, edited, deleted, conflict, deletedConflict, actionable])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let watching = Task { await model.followDirectThreadReplies(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration) }
        defer { watching.cancel() }
        try await Task.sleep(for: .milliseconds(1300))
        let index = try #require(model.conversations.firstIndex { $0.id == chat.id })
        let conflictIndex = try #require(model.conversations[index].messages.firstIndex { $0.id == conflict.id })
        model.conversations[index].messages[conflictIndex].text = "Local edit"
        let deletedConflictIndex = try #require(model.conversations[index].messages.firstIndex { $0.id == deletedConflict.id })
        model.conversations[index].messages[deletedConflictIndex].text = "Keep local edit"
        model.draft = "Keep draft"
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        external.messages[try #require(external.messages.firstIndex { $0.id == edited.id })].text = "External edit"
        external.messages[try #require(external.messages.firstIndex { $0.id == conflict.id })].text = "Conflicting external edit"
        external.messages.removeAll { $0.id == deleted.id || $0.id == deletedConflict.id || $0.id == actionable.id }
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            let messages = model.selectedConversation?.messages ?? []
            if messages.first(where: { $0.id == edited.id })?.text == "External edit",
               !messages.contains(where: { $0.id == deleted.id }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let messages = try #require(model.selectedConversation?.messages)
        #expect(messages.first { $0.id == edited.id }?.text == "External edit")
        #expect(!messages.contains { $0.id == deleted.id })
        #expect(messages.first { $0.id == conflict.id }?.text == "Local edit")
        #expect(messages.first { $0.id == deletedConflict.id }?.text == "Keep local edit")
        #expect(messages.contains { $0.id == actionable.id && $0.deliveryStatus == .failed })
        #expect(model.draft == "Keep draft")
    }

    @Test func followingThreadDoesNotAdoptAnAlreadyStaleReplyAsItsBaseline() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-external-stale-baseline-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), reply = row("Original", reply: root.id, branched: true)
        let chat = Conversation(messages: [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        external.messages[1].text = "Changed before observation"
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        let watching = Task { await model.followDirectThreadReplies(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration) }
        defer { watching.cancel() }
        try await Task.sleep(for: .milliseconds(1300))
        external.messages[1].text = "Changed again"
        let incoming = row("New reply proves refresh ran", reply: root.id, branched: true)
        external.messages.append(incoming)
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        let deadline = ContinuousClock.now + .seconds(4)
        while model.selectedConversation?.messages.contains(where: { $0.id == incoming.id }) != true,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let messages = try #require(model.selectedConversation?.messages)
        #expect(messages.contains { $0.id == incoming.id })
        #expect(messages.first { $0.id == reply.id }?.text == "Original")
    }

    @Test func sparseThreadHydrationKeepsPageOrderAndLocalEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-pages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), secondRoot = row("Second root")
        let older = (0..<300).map { index in
            if index.isMultiple(of: 3) { return row("Thread \(index)", reply: root.id, branched: true) }
            if index % 3 == 1 { return row("Second thread \(index)", reply: secondRoot.id, branched: true) }
            return row("Unrelated \(index)")
        }
        let chat = Conversation(messages: older + [root, secondRoot] + (0..<98).map { row("Latest \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let generation = model.directReferenceGeneration
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: generation)
        let loaded = try #require(model.selectedConversation)
        let targetIDs = Set(older.filter { $0.replyToMessageID == root.id }.map(\.id))
        let initialPage = Set(chat.messages.suffix(100).map(\.id))
        expectNoDifference(loaded.messages.map(\.id), chat.messages.filter { targetIDs.contains($0.id) || initialPage.contains($0.id) }.map(\.id))
        #expect(model.selectedConversationHasOlderMessages)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: secondRoot.id, generation: generation)
        let secondIDs = Set(older.filter { $0.replyToMessageID == secondRoot.id }.map(\.id))
        expectNoDifference(model.selectedConversation?.messages.map(\.id), chat.messages.filter { targetIDs.contains($0.id) || secondIDs.contains($0.id) || initialPage.contains($0.id) }.map(\.id))
        let ci = try #require(model.conversations.firstIndex { $0.id == chat.id })
        let removed = older[297]
        model.conversations[ci].messages.removeAll { $0.id == removed.id }
        let unsaved = row("Unsaved branch", reply: root.id, branched: true)
        model.conversations[ci].messages.append(unsaved)
        model.draft = "KEEP DRAFT"
        await model.loadOlderMessages()
        let paged = try #require(model.selectedConversation)
        #expect(!paged.messages.contains { $0.id == removed.id })
        #expect(paged.messages.last?.id == unsaved.id)
        let pagedIDs = Set(paged.messages.map(\.id))
        expectNoDifference(paged.messages.filter { $0.id != unsaved.id }.map(\.id), chat.messages.filter { pagedIDs.contains($0.id) }.map(\.id))
        #expect(model.selectedConversationHasOlderMessages)
        try await model.loadAllMessages(for: chat.id)
        let full = try #require(model.selectedConversation)
        expectNoDifference(full.messages.map(\.id), chat.messages.filter { $0.id != removed.id }.map(\.id) + [unsaved.id])
        #expect(model.draft == "KEEP DRAFT" && !model.selectedConversationHasOlderMessages)
    }

    @Test func aFullyCoveredThreadSliceCompletesTheHistoryWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-complete-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root")
        let branches = (0..<150).map { row("Thread \($0)", reply: root.id, branched: true) }
        let chat = Conversation(messages: branches + [root] + (0..<99).map { row("Other \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        #expect(!model.selectedConversationHasOlderMessages)
        expectNoDifference(model.selectedConversation?.messages.map(\.id), chat.messages.map(\.id))
    }

    @Test func resolvingAnUnloadedRootReadsOnlyThatThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-unloaded-root-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Unloaded root")
        let unrelated = (0..<200).map { row("Unrelated \($0)") }
        var parent = root.id
        let branches = (0..<120).map { index in
            let value = row("Thread \(index)", reply: parent, branched: true)
            parent = value.id
            return value
        }
        let chat = Conversation(messages: [root] + unrelated + branches)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let visible = try #require(model.selectedConversation?.messages.last)
        #expect(visible.id == branches.last?.id)
        model.draft = "KEEP DRAFT"
        let resolved = try await model.resolveDirectThread(containing: visible.id, in: chat.id, generation: model.directReferenceGeneration)
        #expect(resolved == root.id)
        let hydrated = try #require(model.selectedConversation)
        expectNoDifference(hydrated.messages.map(\.id), [root.id] + branches.map(\.id))
        #expect(model.selectedConversationHasOlderMessages)
        #expect(DirectThreadProjection(messages: hydrated.messages).replies(to: root.id).count == 120)
        #expect(model.draft == "KEEP DRAFT")
    }

    @Test func resolvingAnUnloadedRootNeverCrossesConversations() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-foreign-root-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let foreignRoot = row("FOREIGN PRIVATE ROOT")
        let branch = row("Visible branch", reply: foreignRoot.id, branched: true)
        let chat = Conversation(messages: (0..<120).map { row("Local \($0)") } + [branch])
        let foreign = Conversation(messages: [foreignRoot], updatedAt: chat.updatedAt.addingTimeInterval(-1))
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat, foreign])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.selection == chat.id && model.selectedConversationHasOlderMessages)
        let result = try await model.resolveDirectThread(containing: branch.id, in: chat.id, generation: model.directReferenceGeneration)
        #expect(result == nil)
        #expect(!(model.selectedConversation?.messages ?? []).contains { $0.id == foreignRoot.id || $0.text.contains("FOREIGN PRIVATE ROOT") })
    }

    @Test func threadSliceDoesNotDecodeAnUnrelatedDamagedMessage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-corrupt-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root")
        let branch = row("Target branch", reply: root.id, branched: true)
        let unrelated = row("Unrelated damaged message")
        let chat = Conversation(messages: [branch, unrelated] + (0..<120).map { row("Older \($0)") } + [root] + (0..<99).map { row("Latest \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(directory.appending(path: "conversations.sqlite3").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, "UPDATE messages SET attachments_json='{' WHERE id='\(unrelated.id.uuidString)'", nil, nil, nil) == SQLITE_OK)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        let current = try #require(model.selectedConversation)
        #expect(current.messages.contains { $0.id == branch.id })
        #expect(!current.messages.contains { $0.id == unrelated.id })
        #expect(model.selectedConversationHasOlderMessages)
        await #expect(throws: PersistenceError.invalidData(table: "messages", row: unrelated.id.uuidString, field: "attachments_json")) {
            _ = try await store.conversation(id: chat.id)
        }
    }

    @Test func changedBranchGraphFallsBackToTheCurrentFullSnapshot() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-stale-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root")
        let branches = (0..<120).map { row("Thread \($0)", reply: root.id, branched: true) }
        let chat = Conversation(messages: branches + [root] + (0..<99).map { row("Other \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        model.draft = "Keep draft"
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(directory.appending(path: "conversations.sqlite3").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, "UPDATE messages SET reply_to_message_id='' WHERE id='\(branches[0].id.uuidString)'", nil, nil, nil) == SQLITE_OK)
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        #expect(!model.selectedConversationHasOlderMessages)
        #expect(DirectThreadProjection(messages: try #require(model.selectedConversation).messages).replies(to: root.id).count == 119)
        #expect(model.draft == "Keep draft")
    }

    @Test func sparseThreadReplyCanUseNormalReactionAndPersist() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-reaction-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root"), reply = row("Target reply", reply: root.id, branched: true)
        let chat = Conversation(messages: [reply] + (0..<120).map { row("Unrelated \($0)") } + [root] + (0..<99).map { row("Latest \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        #expect(model.selectedConversationHasOlderMessages)
        model.toggleReaction(conversationID: chat.id, messageID: reply.id, emoji: "👍")
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var persisted: Conversation?
        while ContinuousClock.now < deadline {
            persisted = try await store.conversation(id: chat.id)
            if persisted?.messages.first(where: { $0.id == reply.id })?.reactions.contains(where: { $0.emoji == "👍" }) == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(persisted?.messages.first(where: { $0.id == reply.id })?.reactions.contains(where: { $0.emoji == "👍" }) == true)
        #expect(persisted?.messages.count == chat.messages.count)
        #expect(model.selectedConversationHasOlderMessages)
    }

    @Test func cancelledThreadSliceDoesNotMergeOrDiscardDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-sparse-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Root")
        let branches = (0..<2_000).map { row("Thread \($0)", reply: root.id, branched: true) }
        let chat = Conversation(messages: branches + [root] + (0..<99).map { row("Latest \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        let originalIDs = try #require(model.selectedConversation?.messages.map(\.id))
        let generation = model.directReferenceGeneration
        model.draft = "KEEP DRAFT"
        let task = Task { try await model.loadDirectThreadMessages(for: chat.id, rootID: root.id, generation: generation) }
        for _ in 0..<2_000 {
            if model.loadingMessageHistory.contains(chat.id) { break }
            await Task.yield()
        }
        try #require(model.loadingMessageHistory.contains(chat.id))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        expectNoDifference(model.selectedConversation?.messages.map(\.id), originalIDs)
        #expect(model.selectedConversationHasOlderMessages && !model.loadingMessageHistory.contains(chat.id))
        #expect(model.draft == "KEEP DRAFT")
    }

    @Test func openingPagedThreadLoadsOnlyItsRepliesAndPreservesDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-count-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("VISIBLE ROOT")
        let older = (0..<150).map { row("Older thread reply \($0)", reply: root.id, branched: true) }
        let unrelated = (0..<200).map { row("Earlier unrelated \($0)") }
        let chat = Conversation(messages: older + unrelated + [root] + (0..<99).map { row("Ordinary \($0)") })
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.selectedConversationHasOlderMessages)
        expectNoDifference(model.directThreadReplyCounts(for: try #require(model.selectedConversation))[root.id], 150)
        model.draft = "KEEP MAIN DRAFT"
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: chat.id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: 960, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(500)); host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: "direct-thread-full-count.png"))
            }
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 740, y: 550), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while (model.selectedConversation?.messages.count ?? 0) < 250 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(model.selectedConversationHasOlderMessages)
            #expect(DirectThreadProjection(messages: try #require(model.selectedConversation).messages).replies(to: root.id).count == 150)
            #expect(!(model.selectedConversation?.messages ?? []).contains { $0.text.hasPrefix("Earlier unrelated") })
            #expect(model.draft == "KEEP MAIN DRAFT")
        }
    }

    @Test func timelineHidesResolvedPlainBranchesButRetainsActionableAndUnresolvedRows() {
        let root = row("Root"), ordinary = row("Ordinary", reply: root.id)
        let hidden = row("Finished branch", reply: root.id, branched: true)
        var streaming = row("Streaming", reply: root.id, branched: true); streaming.deliveryStatus = .streaming
        var failed = row("Failed", reply: root.id, branched: true); failed.deliveryStatus = .failed
        var tool = row("Tool result", reply: root.id, branched: true)
        tool.toolActivities = [.init(id: "fixture", name: "fixture", status: .succeeded)]
        var card = row("Question", reply: root.id, branched: true)
        card.transcriptCards = [.init(lifecycle: .waiting, payload: .widget(.init(title: "Question", widgetKind: "choice")))]
        let missing = row("Root not loaded", reply: UUID(), branched: true)
        let messages = [root, ordinary, hidden, streaming, failed, tool, card, missing]
        let projection = DirectThreadProjection(messages: messages)
        expectNoDifference(projection.mainTimeline(from: messages).map(\.id), [root.id, ordinary.id, streaming.id, failed.id, tool.id, card.id, missing.id])
        expectNoDifference(projection.replies(to: root.id).map(\.id), [hidden.id, streaming.id, failed.id, tool.id, card.id])
        // If the older root is not loaded, its descendants stay visible.
        let partial = [hidden]
        expectNoDifference(DirectThreadProjection(messages: partial).mainTimeline(from: partial).map(\.id), [hidden.id])
    }

    @Test func aBranchHeavyWindowStillShowsItsRootAndNormalMessages() {
        let root = row("Root")
        let branches = (0..<250).map { row("Branch \($0)", reply: root.id, branched: true) }
        let messages = [root] + branches
        let state = TranscriptPresentationState(messages: messages)
        let main = DirectThreadProjection(messages: messages).mainTimeline(from: messages)
        expectNoDifference(main.suffix(state.renderedCount).map(\.id), [root.id])

        let ordinary = (0..<150).map { row("Normal \($0)") }
        let mixed = [root] + branches + ordinary
        var paging = TranscriptPresentationState(messages: mixed)
        let timeline = DirectThreadProjection(messages: mixed).mainTimeline(from: mixed)
        #expect(timeline.count > paging.renderedCount)
        #expect(!timeline.suffix(paging.renderedCount).contains(where: { $0.id == root.id }))
        paging.loadOlder()
        #expect(timeline.suffix(paging.renderedCount).contains(where: { $0.id == root.id }))
    }

    @Test func pagedHistoryKeepsUnresolvedBranchesUntilTheRootIsLoaded() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-pages-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Older root")
        let branches = (0..<250).map { row("Branch \($0)", reply: root.id, branched: true) }
        let chat = Conversation(messages: [root] + branches)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let newest = try await store.messagePage(conversationID: chat.id, limit: 100)
        var loaded = newest.items
        #expect(DirectThreadProjection(messages: loaded).mainTimeline(from: loaded).count == 100)
        var cursor = newest.continuation
        while let current = cursor {
            let page = try await store.messagePage(conversationID: chat.id, before: current, limit: 100)
            loaded = page.items + loaded
            cursor = page.continuation
        }
        let projection = DirectThreadProjection(messages: loaded)
        expectNoDifference(projection.mainTimeline(from: loaded).map(\.id), [root.id])
        #expect(projection.replies(to: root.id).count == 250)
    }

    @Test func independentThreadDraftsPersistAndSendOnlyToTheirOwnRoot() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-composers-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap(); await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let first = row("First root"), second = row("Second root")
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [first, second]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        model.draft = "MAIN_DRAFT"
        let generation = model.directReferenceGeneration
        await model.loadDirectThreadDraft(conversationID: id, rootID: first.id, generation: generation)
        await model.loadDirectThreadDraft(conversationID: id, rootID: second.id, generation: generation)
        model.setDirectThreadDraft("FIRST_DRAFT", conversationID: id, rootID: first.id)
        model.setDirectThreadDraft("SECOND_DRAFT", conversationID: id, rootID: second.id)
        model.sendDirectThreadMessage(conversationID: id, rootID: first.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            if model.selectedConversation?.messages.contains(where: { $0.text == "FIRST_DRAFT" }) == true,
               !model.running.contains(id) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let sent = try #require(model.selectedConversation?.messages.first { $0.text == "FIRST_DRAFT" })
        #expect(sent.branched && sent.replyToMessageID == first.id)
        #expect(model.draft == "MAIN_DRAFT")
        #expect(model.directThreadDrafts[id]?[first.id] == "")
        #expect(model.directThreadDrafts[id]?[second.id] == "SECOND_DRAFT")
        let draftsURL = directory.appending(path: "composer-drafts.json")
        let saveDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < saveDeadline {
            if (try? await ComposerDraftStore(url: draftsURL).threadDraft(for: id, rootID: second.id)) == "SECOND_DRAFT" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let reopened = ComposerDraftStore(url: draftsURL)
        #expect(try await reopened.threadDraft(for: id, rootID: first.id) == "")
        #expect(try await reopened.threadDraft(for: id, rootID: second.id) == "SECOND_DRAFT")
        #expect(try await reopened.draft(for: id) == "MAIN_DRAFT")
        let restored = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await restored.bootstrap()
        #expect(restored.selection == id)
        await restored.loadDirectThreadDraft(conversationID: id, rootID: second.id, generation: restored.directReferenceGeneration)
        #expect(restored.directThreadDrafts[id]?[second.id] == "SECOND_DRAFT")
        model.sendDirectThreadMessage(conversationID: id, rootID: UUID())
        #expect(model.directThreadDrafts[id]?[second.id] == "SECOND_DRAFT")
        model.sendDirectThreadMessage(conversationID: id, rootID: second.id)
        model.conversations[index].messages.removeAll { $0.id == second.id }
        let failureDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while model.running.contains(id) && ContinuousClock.now < failureDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.directThreadDrafts[id]?[second.id] == "SECOND_DRAFT")
        #expect(model.draft == "MAIN_DRAFT")
        #expect(!(model.selectedConversation?.messages ?? []).contains { $0.text == "SECOND_DRAFT" })
        let restoreDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < restoreDeadline {
            if (try? await ComposerDraftStore(url: draftsURL).threadDraft(for: id, rootID: second.id)) == "SECOND_DRAFT" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try await reopened.remove(for: id)
        #expect(try await reopened.threadDraft(for: id, rootID: second.id) == "")
    }

    @Test func resolvingVisibleBranchLoadsOlderRootAndPreservesDraft() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-resolve-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Older root")
        var previous = root.id
        let branches = (0..<250).map { index in
            let value = row("Branch \(index)", reply: previous, branched: true)
            previous = value.id
            return value
        }
        let chat = Conversation(messages: [root] + branches)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        #expect(model.selection == chat.id && model.selectedConversationHasOlderMessages)
        let visible = try #require(model.selectedConversation?.messages.last)
        #expect(DirectThreadProjection(messages: try #require(model.selectedConversation).messages).root(containing: visible.id) == nil)
        model.draft = "Keep draft"
        let generation = model.directReferenceGeneration
        let resolved = try await model.resolveDirectThread(containing: visible.id, in: chat.id, generation: generation)
        #expect(resolved == root.id)
        #expect(model.selectedConversation?.messages.count == 251)
        #expect(model.draft == "Keep draft")
        #expect(!model.selectedConversationHasOlderMessages)
        #expect(DirectThreadProjection(messages: try #require(model.selectedConversation).messages).replies(to: root.id).count == 250)
        model.selection = nil
        await #expect(throws: CancellationError.self) {
            try await model.resolveDirectThread(containing: visible.id, in: chat.id, generation: generation)
        }
    }

    @Test(arguments: [false, true]) func unresolvedBranchOffersAWindowControlToOpenItsThread(includesUnrelated: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-resolve-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("Older root")
        let branches = (0..<101).map { row("BRANCH \($0)", reply: root.id, branched: true) }
        let unrelated = includesUnrelated ? (0..<200).map { row("OLDER UNRELATED \($0)") } : []
        let chat = Conversation(messages: [root] + unrelated + branches)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        model.draft = "Draft retained"
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: chat.id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: 600, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: "direct-thread-resolve.png"))
            }
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 550, y: 485), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while model.selectedConversation?.messages.contains(where: { $0.id == root.id }) != true && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(model.selectedConversation?.messages.contains { $0.id == root.id } == true)
            #expect(model.selectedConversationHasOlderMessages == includesUnrelated)
            if includesUnrelated { #expect(!(model.selectedConversation?.messages ?? []).contains { $0.text.hasPrefix("OLDER UNRELATED") }) }
            #expect(model.draft == "Draft retained")
            try await Task.sleep(for: .milliseconds(300))
            model.setDirectThreadDraft("Thread reply", conversationID: chat.id, rootID: root.id)
            model.sendDirectThreadMessage(conversationID: chat.id, rootID: root.id)
            let sendDeadline = ContinuousClock.now.advanced(by: .seconds(10))
            while ContinuousClock.now < sendDeadline {
                if model.selectedConversation?.messages.contains(where: { $0.text == "Thread reply" }) == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = try #require(model.selectedConversation?.messages.first(where: { $0.text == "Thread reply" }))
            #expect(sent.branched && sent.replyToMessageID == root.id)
            #expect(model.draft == "Draft retained")
        }
    }

    @Test func longBranchChainsResolveWithoutRecursion() {
        let root = row("Root")
        var messages = [root], parent = root.id
        for index in 0..<5_000 {
            let child = row("\(index)", reply: parent, branched: true)
            messages.append(child); parent = child.id
        }
        let projection = DirectThreadProjection(messages: messages)
        #expect(projection.replies(to: root.id).count == 5_000)
        #expect(projection.root(containing: parent) == root.id)
        let edges = messages.filter(\.branched).map { MessageBranchEdge(id: $0.id, parentID: $0.replyToMessageID) }
        expectNoDifference(DirectThreadProjection.completeReplyCounts(messages: [root], loadedIDs: [root.id], edges: edges)[root.id], 5_000)
    }

    @Test func closeControlRespondsInARealWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("Original"), reply = row("Thread reply")
        let conversation = Conversation(messages: [root, reply])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIAsyncRenderTurn(language: "en") {
            var closed = false
            let view = DirectThreadPanel(conversation: conversation, rootID: root.id, replies: [reply],
                references: nil, referenceGeneration: model.directReferenceGeneration,
                onClose: { closed = true }, onJumpOutside: { _ in })
                .environmentObject(model).environment(\.locale, Locale(identifier: "en"))
            let host = NSHostingView(rootView: view)
            host.frame = .init(x: 0, y: 0, width: 360, height: 520)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(400))
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 333, y: 496), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(closed)
        }
    }

    @Test(arguments: [false, true]) func threadSummaryOpensTheActualChatPanel(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-chat-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("ORIGINAL_ROOT_TEXT")
        let reply = row("BRANCH_TEXT", reply: root.id, branched: true)
        let conversation = Conversation(title: "Thread window", messages: [root, reply])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ChatDetailView(conversation: conversation)
                .environmentObject(model).environment(\.locale, Locale(identifier: "en")))
            let width: CGFloat = compact ? 600 : 960
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: compact ? "direct-thread-main-compact.png" : "direct-thread-main.png"))
            }
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: compact ? 500 : 740, y: 592), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(!model.replyingInThread && model.replyingToMessageID == nil)
            #expect(model.directThreadDrafts[conversation.id]?[root.id] == "")
            host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: compact ? "direct-thread-open-compact.png" : "direct-thread-open.png"))
            }
            model.draft = "Keep this draft"
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: width - 27, y: 642), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(model.replyingToMessageID == nil && !model.replyingInThread)
            #expect(model.draft == "Keep this draft")
        }
    }

    @Test func openingThreadPanelRefreshesNewExternalReplies() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-refresh-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("ORIGINAL_ROOT_TEXT"), reply = row("BRANCH_TEXT", reply: root.id, branched: true)
        let chat = Conversation(title: "Thread window", messages: [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        var external = try #require(try await store.conversation(id: chat.id))
        let loaded = Set(external.messages.map(\.id))
        let incoming = row("NEW_EXTERNAL_REPLY", reply: reply.id, branched: true)
        external.messages.append(incoming)
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: chat.id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: 960, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(500))
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 740, y: 592), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while model.selectedConversation?.messages.contains(where: { $0.id == incoming.id }) != true,
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(model.selectedConversation?.messages.contains { $0.id == incoming.id } == true)
            #expect(model.directThreadDrafts[chat.id]?[root.id] == "")
        }
    }

    @Test func openThreadPanelFollowsExternalRepliesUntilClosed() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-follow-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = row("ORIGINAL_ROOT_TEXT"), reply = row("BRANCH_TEXT", reply: root.id, branched: true)
        let chat = Conversation(title: "Thread window", messages: [root, reply])
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: chat.id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: 960, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            @MainActor func click(_ point: NSPoint) throws {
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            try click(.init(x: 740, y: 592))
            try await Task.sleep(for: .milliseconds(500))
            model.setDirectThreadDraft("Keep thread draft", conversationID: chat.id, rootID: root.id)
            let chatIndex = try #require(model.conversations.firstIndex { $0.id == chat.id })
            let replyIndex = try #require(model.conversations[chatIndex].messages.firstIndex { $0.id == reply.id })
            model.conversations[chatIndex].messages[replyIndex].text = "Local edit"
            var external = try #require(try await store.conversation(id: chat.id))
            let loaded = Set(external.messages.map(\.id))
            let incoming = row("EXTERNAL_WHILE_OPEN", reply: reply.id, branched: true)
            external.messages.append(incoming)
            try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
            let deadline = ContinuousClock.now + .seconds(4)
            while model.selectedConversation?.messages.contains(where: { $0.id == incoming.id }) != true,
                  ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(model.selectedConversation?.messages.contains { $0.id == incoming.id } == true)
            #expect(model.selectedConversation?.messages.first { $0.id == reply.id }?.text == "Local edit")
            #expect(model.directThreadDrafts[chat.id]?[root.id] == "Keep thread draft")
            let secondLoaded = Set(external.messages.map(\.id))
            let unrelated = row("EXTERNAL_MAIN_WHILE_OPEN")
            let second = row("SECOND_EXTERNAL_WHILE_OPEN", reply: incoming.id, branched: true)
            external.messages.append(contentsOf: [unrelated, second])
            try await store.upsert(external, replacingLoadedMessageIDs: secondLoaded, historyComplete: true)
            let secondDeadline = ContinuousClock.now + .seconds(4)
            while model.selectedConversation?.messages.contains(where: { $0.id == second.id }) != true,
                  ContinuousClock.now < secondDeadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(model.selectedConversation?.messages.contains { $0.id == second.id } == true)
            #expect(model.selectedConversation?.messages.contains { $0.id == unrelated.id } == true)
            try click(.init(x: 933, y: 642))
            try await Task.sleep(for: .milliseconds(250))
            let loadedAfterClose = Set(external.messages.map(\.id))
            let afterClose = row("EXTERNAL_AFTER_CLOSE", reply: second.id, branched: true)
            external.messages.append(afterClose)
            try await store.upsert(external, replacingLoadedMessageIDs: loadedAfterClose, historyComplete: true)
            try await Task.sleep(for: .milliseconds(1500))
            #expect(model.selectedConversation?.messages.contains { $0.id == afterClose.id } == false)
        }
    }

    @Test(arguments: [false, true], ["summary", "search-live", "search-before"]) func windowSendsConsecutiveMessagesIntoTheOpenThread(compact: Bool, entry: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-window-send-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let root = row("ROOT_MESSAGE"), branch = row("BRANCH_MESSAGE", reply: root.id, branched: true)
        model.conversations[index].title = "Thread window"
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [root, branch]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        let hit = GlobalMessageSearchHit(conversationID: id, messageID: branch.id,
            role: branch.role, timestamp: branch.createdAt, snippet: branch.text)
        if entry == "search-before" { await model.openGlobalMessageSearchHit(hit) }
        try await withUIAsyncRenderTurn(language: "en") {
            let width: CGFloat = compact ? 600 : 960
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            @MainActor func click(_ point: NSPoint) throws {
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            if entry != "summary" {
                if entry == "search-live" { await model.openGlobalMessageSearchHit(hit) }
                try await Task.sleep(for: .milliseconds(250))
                #expect(model.requestedMessageJumpID == nil)
                #expect(!model.replyingInThread)
            } else {
                try click(.init(x: compact ? 500 : 740, y: 592))
                try await Task.sleep(for: .milliseconds(100))
                #expect(!model.replyingInThread && model.replyingToMessageID == nil)
            }
            for text in ["First thread turn", "Second thread turn"] {
                model.setDirectThreadDraft(text, conversationID: id, rootID: root.id)
                try await Task.sleep(for: .milliseconds(100))
                try click(.init(x: compact ? 565 : 925, y: 134))
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while ContinuousClock.now < deadline {
                    let messages = model.conversations.first(where: { $0.id == id })?.messages ?? []
                    if messages.contains(where: { $0.text == text }) && !model.running.contains(id) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let message = try #require(model.conversations.first(where: { $0.id == id })?.messages.first(where: { $0.text == text }))
                #expect(message.branched && message.replyToMessageID == root.id)
            }
            let saved = try #require(try await store.conversation(id: id))
            #expect(saved.messages.filter { $0.text.hasSuffix("thread turn") }.allSatisfy { $0.branched && $0.replyToMessageID == root.id })
        }
    }

    @Test(arguments: [false, true]) func windowSendsThreadTextWithItsAttachedFile(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-file-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap(); await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let root = row("ROOT_MESSAGE"), branch = row("BRANCH_MESSAGE", reply: root.id, branched: true)
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [root, branch]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        let file = directory.appending(path: "report.txt"); try Data("Attached test report".utf8).write(to: file)
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: compact ? 600 : 960, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(400))
            await model.openGlobalMessageSearchHit(.init(conversationID: id, messageID: branch.id,
                role: branch.role, timestamp: branch.createdAt, snippet: branch.text))
            try await Task.sleep(for: .milliseconds(200))
            let importTask = try #require(model.importDirectThreadAttachments([file], conversationID: id, rootID: root.id))
            await importTask.value
            model.draft = "MAIN DRAFT"
            model.setDirectThreadDraft("THREAD WITH FILE", conversationID: id, rootID: root.id)
            try await Task.sleep(for: .milliseconds(300)); host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: compact ? "direct-thread-attachment-compact.png" : "direct-thread-attachment.png"))
            }
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: compact ? 565 : 925, y: 134), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while ContinuousClock.now < deadline {
                if model.selectedConversation?.messages.contains(where: { $0.text == "THREAD WITH FILE" }) == true,
                   !model.running.contains(id) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = try #require(model.selectedConversation?.messages.first { $0.text == "THREAD WITH FILE" })
            #expect(sent.branched && sent.replyToMessageID == root.id)
            #expect(sent.attachments.map(\.filename) == ["report.txt"])
            #expect(model.draft == "MAIN DRAFT" && model.pendingAttachments.isEmpty)
        }
    }

    @Test(arguments: [false, true]) func searchingAnotherThreadKeepsDraftAndChangesSendTarget(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-switch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap(); await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let first = row("First root"), second = row("Second root")
        let firstBranch = row("First branch", reply: first.id, branched: true)
        let secondBranch = row("Second branch", reply: second.id, branched: true)
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [first, firstBranch, second, secondBranch]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        func hit(_ message: ChatMessage) -> GlobalMessageSearchHit {
            .init(conversationID: id, messageID: message.id, role: message.role, timestamp: message.createdAt, snippet: message.text)
        }
        try await withUIAsyncRenderTurn(language: "en") {
            let width: CGFloat = compact ? 600 : 960
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(400))
            await model.openGlobalMessageSearchHit(hit(firstBranch))
            try await Task.sleep(for: .milliseconds(200))
            model.setDirectThreadDraft("First draft", conversationID: id, rootID: first.id)
            model.draft = "Preserved draft"
            await model.openGlobalMessageSearchHit(hit(secondBranch))
            try await Task.sleep(for: .milliseconds(250))
            #expect(model.draft == "Preserved draft")
            #expect(model.replyingToMessageID == nil)
            #expect(model.directThreadDrafts[id]?[first.id] == "First draft")
            model.setDirectThreadDraft("Second draft", conversationID: id, rootID: second.id)
            model.sendDirectThreadMessage(conversationID: id, rootID: second.id)
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while ContinuousClock.now < deadline {
                if model.conversations.first(where: { $0.id == id })?.messages.contains(where: { $0.text == "Second draft" }) == true,
                   !model.running.contains(id) { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let sent = try #require(model.conversations.first(where: { $0.id == id })?.messages.first(where: { $0.text == "Second draft" }))
            #expect(sent.branched && sent.replyToMessageID == second.id)
            #expect(model.draft == "Preserved draft")
        }
    }

    @Test(arguments: [false, true]) func findMovesBetweenHiddenThreadAndMainTimeline(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-find-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap(); await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let root = row("Root"), branch = row("SEARCH_KEY branch", reply: root.id, branched: true)
        let ordinary = row("SEARCH_KEY ordinary")
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [root, branch, ordinary]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        try await withUIAsyncRenderTurn(language: "en") {
            let width: CGFloat = compact ? 600 : 960
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            @MainActor func clickSend() throws {
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: compact ? 557 : 835, y: 42), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            @MainActor func send(_ value: String, branched: Bool) async throws {
                if branched {
                    model.setDirectThreadDraft(value, conversationID: id, rootID: root.id)
                    model.sendDirectThreadMessage(conversationID: id, rootID: root.id)
                } else {
                    model.draft = value; try await Task.sleep(for: .milliseconds(100)); try clickSend()
                }
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while ContinuousClock.now < deadline {
                    if model.conversations.first(where: { $0.id == id })?.messages.contains(where: { $0.text == value }) == true,
                       !model.running.contains(id) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let sent = try #require(model.conversations.first(where: { $0.id == id })?.messages.first(where: { $0.text == value }))
                #expect(sent.branched == branched)
                expectNoDifference(sent.replyToMessageID, branched ? root.id : nil)
            }
            try await Task.sleep(for: .milliseconds(400))
            NotificationCenter.default.post(name: .filiconFindInChat, object: id)
            try await Task.sleep(for: .milliseconds(200))
            @MainActor func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
            let field = try #require(descendants(host).compactMap { $0 as? NSTextField }.first {
                ["Find in this chat", "在此聊天中查詢", "在此聊天中查找"].contains($0.placeholderString ?? "")
            })
            window.makeFirstResponder(field)
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("SEARCH_KEY", replacementRange: NSRange(location: 0, length: 0))
            try await Task.sleep(for: .milliseconds(200))
            try await send("Search thread send", branched: true)
            window.makeFirstResponder(field)
            let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            window.sendEvent(enter)
            try await Task.sleep(for: .milliseconds(200))
            try await send("Search main send", branched: false)
        }
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func panelAndThreadSummaryRenderInSevenLanguages(language: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-panel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("The original discussion message.")
        let child = row("A longer thread reply for layout and accessibility.", reply: root.id, branched: true)
        let conversation = Conversation(messages: [root, child])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIRenderTurn(language: language) {
            if language != "en" {
                for key in ["View thread", "Close thread", "Thread message"] { #expect(FiliconLocalization.string(key) != key) }
            }
            for dark in [false, true] {
                let view = DirectThreadPanel(conversation: conversation, rootID: root.id, replies: [child],
                    references: nil, referenceGeneration: model.directReferenceGeneration, onClose: {}, onJumpOutside: { _ in })
                    .environmentObject(model).environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 360, height: 520)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(try #require(bitmap.representation(using: .png, properties: [:])).count > 1_000)
            }
        }
    }
}
