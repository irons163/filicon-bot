import Foundation
import Testing
import FiliconDomain
import FiliconAppServices
import CSQLite
@testable import Filicon

@Suite("Workspace navigation app bridge")
struct WorkspaceNavigationBridgeTests {
    @MainActor private func eventually(sourceLocation: SourceLocation = #_sourceLocation,
                                      _ predicate: () async -> Bool) async throws {
        for _ in 0..<800 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "WorkspaceNavigationTestTimeout", code: Int(sourceLocation.line),
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting at \(sourceLocation.fileID):\(sourceLocation.line)"])
    }

    @Test(arguments: [20, 240], ["back", "forward"])
    @MainActor func historicalNavigationLoadsThreadsEvictedByRootPaging(count: Int, direction: String) async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-navigation-tests/\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var first = Conversation(title: "First older navigation thread", messages: (0..<count).map {
            ChatMessage(role: .user, text: "Retain first input \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        var target = Conversation(title: "Second older navigation thread", messages: (0..<count).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Retain target message \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date.addingTimeInterval(1))
        DirectMessageAddressing.assignMissing(in: &first)
        DirectMessageAddressing.assignMissing(in: &target)
        let peers = (0..<55).map {
            Conversation(title: "Newer navigation peer \($0)", messages: [
                .init(role: .user, text: "Keep complete peer \($0)", createdAt: date)
            ], updatedAt: date.addingTimeInterval(Double($0 + 10)))
        }
        let newest = try #require(peers.last)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([first, target] + peers)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.loadMoreConversations()
        model.selectRoute(.conversation(first.id))
        try await eventually { model.selectedConversation?.messages == Array(first.messages.suffix(min(count, 100))) && !model.loadingMessageHistory.contains(first.id) }
        let firstDraft = "First thread's unsent composer"
        model.draft = firstDraft
        model.selectRoute(.conversation(target.id))
        let window = Array(target.messages.suffix(min(count, 100)))
        try await eventually { model.selectedConversation?.messages == window && !model.loadingMessageHistory.contains(target.id) }
        let targetDraft = "Target thread's own unsent composer"
        model.draft = targetDraft
        model.selectRoute(.conversation(newest.id))
        try await eventually { model.selectedConversation?.messages == newest.messages && !model.loadingMessageHistory.contains(newest.id) }
        let newestDraft = "Keep the current newer composer's text"
        model.draft = newestDraft
        if direction == "forward" {
            model.goBack()
            try await eventually { model.selection == target.id && model.draft == targetDraft }
            model.goBack()
            try await eventually { model.selection == first.id && model.draft == firstDraft }
        }
        await model.reloadRootWorkspace()
        try #require(!model.conversations.contains { $0.id == target.id })
        let entries = model.navigationHistory.entries
        let index = model.navigationHistory.index
        if direction == "back" { model.goBack() } else { model.goForward() }
        try await eventually {
            model.route == .conversation(target.id) && model.selectedConversation?.messages == window
                && model.draft == targetDraft && !model.loadingMessageHistory.contains(target.id)
        }
        #expect(model.navigationHistory.entries == entries)
        #expect(model.navigationHistory.index == index + (direction == "back" ? -1 : 1))
        #expect(model.navigationHistory.current == .conversation(target.id))
        #expect(model.selectedConversationHasOlderMessages == (count > 100))
        #expect(model.conversations.filter { $0.id == target.id }.count == 1)
        await model.loadMoreConversations()
        #expect(model.conversations.count == 57 && Set(model.conversations.map(\.id)).count == 57)
        #expect(model.selectedConversation?.messages == window)
        if count > 100 {
            await model.loadOlderMessages()
            #expect(model.selectedConversation?.messages == Array(target.messages.suffix(200)))
        }
        let title = "Renamed after historical navigation"
        model.renameConversation(id: target.id, title: title)
        try await eventually {
            guard let saved = try? await store.conversation(id: target.id), saved.title == title,
                  let ledger = try? StorageQuotaLedger.live(dataRoot: root) else { return false }
            let record = await ledger.record(scope: "conversation", key: target.id.uuidString)
            let usage = await ledger.usage()
            return record?.generation == 2 && usage.reservationCount == 0
        }
        let saved = try #require(try await store.conversation(id: target.id))
        #expect(saved.messages == target.messages && saved.messageAddressReservations == target.messageAddressReservations)
        #expect(try await store.conversation(id: first.id) == first)
        for peer in peers { #expect(try await store.conversation(id: peer.id) == peer) }
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @MainActor private struct HistoricalFixture {
        let root: URL
        let store: ConversationStore
        let model: AppModel
        let first: Conversation
        let target: Conversation
        let peers: [Conversation]
        let firstDraft = "Keep the first historical composer"
        let targetDraft = "Keep the target historical composer"
        let newestDraft = "Keep the newest historical composer"
    }

    @MainActor private func historicalFixture(count: Int = 240, direction: String = "back") async throws -> HistoricalFixture {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-navigation-tests/\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            let date = Date(timeIntervalSince1970: 1_000)
            var first = Conversation(title: "Keep first historical thread", messages: (0..<count).map {
                ChatMessage(role: .user, text: "Original first message \($0)", createdAt: date.addingTimeInterval(Double($0)))
            }, updatedAt: date)
            var target = Conversation(title: "Keep target historical thread", messages: (0..<count).map {
                ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                            text: "Original target message \($0)", createdAt: date.addingTimeInterval(Double($0)))
            }, updatedAt: date.addingTimeInterval(1))
            DirectMessageAddressing.assignMissing(in: &first)
            DirectMessageAddressing.assignMissing(in: &target)
            let peers = (0..<55).map {
                Conversation(title: "Keep newer historical peer \($0)", messages: [
                    .init(role: .user, text: "Retained peer message \($0)", createdAt: date)
                ], updatedAt: date.addingTimeInterval(Double($0 + 10)))
            }
            let newest = try #require(peers.last)
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            try await store.save([first, target] + peers)
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            let f = HistoricalFixture(root: root, store: store, model: model, first: first, target: target, peers: peers)
            await model.bootstrap()
            await model.loadMoreConversations()
            model.selectRoute(.conversation(first.id))
            try await eventually { model.selectedConversation?.messages == Array(first.messages.suffix(min(count, 100))) && !model.loadingMessageHistory.contains(first.id) }
            model.draft = f.firstDraft
            model.selectRoute(.conversation(target.id))
            try await eventually { model.selectedConversation?.messages == Array(target.messages.suffix(min(count, 100))) && !model.loadingMessageHistory.contains(target.id) }
            model.draft = f.targetDraft
            model.selectRoute(.conversation(newest.id))
            try await eventually { model.selectedConversation?.messages == newest.messages && !model.loadingMessageHistory.contains(newest.id) }
            model.draft = f.newestDraft
            if direction == "forward" {
                model.goBack()
                try await eventually { model.selection == target.id && model.draft == f.targetDraft }
                model.goBack()
                try await eventually { model.selection == first.id && model.draft == f.firstDraft }
            }
            await model.reloadRootWorkspace()
            try #require(!model.conversations.contains { $0.id == target.id })
            return f
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private func executeSQL(_ statement: String, at url: URL) throws {
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK)
    }

    @Test(arguments: ["back", "forward"])
    @MainActor func missingHistoricalThreadPrunesOnlyItsDestinationAndKeepsDrafts(direction: String) async throws {
        let f = try await historicalFixture(direction: direction)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try #require(f.model.selectedConversation)
        let draft = f.model.draft
        try await f.store.delete(id: f.target.id)
        if direction == "back" { f.model.goBack() } else { f.model.goForward() }
        try await eventually {
            f.model.route == .search && !f.model.navigationHistory.entries.contains(.conversation(f.target.id))
        }
        #expect(f.model.selection == source.id && f.model.selectedConversation == source && f.model.draft == draft)
        #expect(f.model.navigationHistory.entries.contains(.conversation(f.first.id)))
        #expect(!f.model.conversations.contains { $0.id == f.target.id })
        try await eventually {
            guard let data = try? Data(contentsOf: f.root.appending(path: "composer-drafts.json")),
                  let values = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
            return values[f.target.id.uuidString] == f.targetDraft && values[f.first.id.uuidString] == f.firstDraft
        }
        #expect(try await f.store.conversation(id: f.target.id) == nil)
        #expect(try await f.store.conversation(id: f.first.id) == f.first)
        for peer in f.peers { #expect(try await f.store.conversation(id: peer.id) == peer) }
    }

    @Test(arguments: ["back", "forward"])
    @MainActor func unreadableHistoricalMetadataPreservesTheCommittedRouteAndHistory(direction: String) async throws {
        let f = try await historicalFixture(direction: direction)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let history = f.model.navigationHistory, route = f.model.route
        let source = try #require(f.model.selectedConversation), draft = f.model.draft
        let previousError = f.model.errorMessage
        let database = f.root.appending(path: "conversations.sqlite3")
        try executeSQL("UPDATE conversations SET message_addresses_json='invalid retained historical metadata' WHERE id='\(f.target.id.uuidString)'", at: database)
        if direction == "back" { f.model.goBack() } else { f.model.goForward() }
        try await eventually { f.model.errorMessage != previousError }
        #expect(f.model.route == route && f.model.selectedConversation == source && f.model.draft == draft)
        #expect(f.model.navigationHistory == history)
        #expect(f.model.canGoBack == history.canGoBack && f.model.canGoForward == history.canGoForward)
        #expect(!f.model.conversations.contains { $0.id == f.target.id })
        let payload = String(decoding: try JSONEncoder().encode(f.target.messageAddressReservations), as: UTF8.self)
            .replacingOccurrences(of: "'", with: "''")
        try executeSQL("UPDATE conversations SET message_addresses_json='\(payload)' WHERE id='\(f.target.id.uuidString)'", at: database)
        if direction == "back" { f.model.goBack() } else { f.model.goForward() }
        let window = Array(f.target.messages.suffix(100))
        try await eventually { f.model.selectedConversation?.messages == window && f.model.draft == f.targetDraft && !f.model.loadingMessageHistory.contains(f.target.id) }
        #expect(f.model.navigationHistory.entries == history.entries)
        #expect(f.model.navigationHistory.index == history.index + (direction == "back" ? -1 : 1))
        #expect(try await f.store.conversation(id: f.target.id) == f.target)
        #expect(try await f.store.conversation(id: f.first.id) == f.first)
        for peer in f.peers { #expect(try await f.store.conversation(id: peer.id) == peer) }
    }

    @Test(arguments: ["back-back", "back-forward", "back-plugins", "back-account", "back-delete-first", "back-delete-target"])
    @MainActor func newerNavigationOrDeletionInvalidatesAPendingHistoricalLookup(action: String) async throws {
        let f = try await historicalFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let before = f.model.navigationHistory
        let newest = try #require(f.peers.last)
        f.model.goBack()
        switch action {
        case "back-back": f.model.goBack()
        case "back-forward": f.model.goForward()
        case "back-plugins": f.model.selectRoute(.plugins)
        case "back-account": await f.model.cancelAutoReviewApprovals(nextAccountID: "isolated-navigation-account")
        default:
            let id = action == "back-delete-first" ? f.first.id : f.target.id
            f.model.deleteConversation(id: id)
            try await eventually {
                guard (try? await f.store.conversationMetadata(id: id)) == nil,
                      let pending = try? await f.store.pendingDeletions(), pending.isEmpty,
                      let ledger = try? StorageQuotaLedger.live(dataRoot: f.root) else { return false }
                let record = await ledger.record(scope: "conversation", key: id.uuidString)
                let usage = await ledger.usage()
                return record == nil && usage.reservationCount == 0
            }
            #expect(!f.model.navigationHistory.entries.contains(.conversation(id)))
        }
        if action == "back-back" {
            try await eventually { f.model.selectedConversation?.messages == Array(f.first.messages.suffix(100)) && f.model.draft == f.firstDraft && !f.model.loadingMessageHistory.contains(f.first.id) }
            #expect(f.model.navigationHistory.entries == before.entries && f.model.navigationHistory.index == before.index - 2)
        } else {
            try await Task.sleep(for: .milliseconds(50))
            #expect(f.model.route == (action == "back-plugins" ? .plugins : .conversation(newest.id)))
            #expect(f.model.selection == newest.id && f.model.selectedConversation?.messages == newest.messages && f.model.draft == f.newestDraft)
            if action == "back-forward" || action == "back-account" { #expect(f.model.navigationHistory == before) }
        }
        #expect(!f.model.conversations.contains { $0.id == f.target.id })
        if action != "back-delete-target" { #expect(try await f.store.conversation(id: f.target.id) == f.target) }
        if action != "back-delete-first" { #expect(try await f.store.conversation(id: f.first.id) == f.first) }
        for peer in f.peers { #expect(try await f.store.conversation(id: peer.id) == peer) }
    }

    @Test(arguments: [20, 240])
    @MainActor func historicalCacheKeepsUnsavedWindowChangesAndComposer(count: Int) async throws {
        let f = try await historicalFixture(count: count)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.model.goBack()
        let window = Array(f.target.messages.suffix(min(count, 100)))
        try await eventually { f.model.selectedConversation?.messages == window && f.model.draft == f.targetDraft && !f.model.loadingMessageHistory.contains(f.target.id) }
        let index = try #require(f.model.conversations.firstIndex { $0.id == f.target.id })
        var edited = window
        edited[0].text = "Keep unsaved historical correction"
        f.model.conversations[index].messages = edited
        let draft = "Keep the current historical composer through forward and back"
        f.model.draft = draft
        f.model.goForward()
        try await eventually { f.model.draft == f.newestDraft }
        f.model.goBack()
        try await eventually { f.model.selectedConversation?.messages == edited && f.model.draft == draft }
        #expect(try await f.store.conversation(id: f.target.id) == f.target)
        let expected = Array(f.target.messages.dropLast(window.count)) + edited
        try await f.model.loadAllMessages(for: f.target.id)
        #expect(f.model.selectedConversation?.messages == expected)
        #expect(try await f.store.conversation(id: f.first.id) == f.first)
        for peer in f.peers { #expect(try await f.store.conversation(id: peer.id) == peer) }
    }

    @Test func everyRouteRoundTripsWithoutChangingConversationIdentity() {
        let id = UUID()
        let routes: [WorkspaceRoute] = [
            .conversation(id), .search, .agents, .groups, .automations,
            .channels, .mcp, .computer, .plugins, .hiddenChats,
            .sharedRooms, .account,
        ]
        for route in routes {
            #expect(WorkspaceRoute(route.navigationDestination) == route)
        }
        #expect(WorkspaceRoute(.conversation(id)) == .conversation(id))
    }

    @Test @MainActor func appNavigationRecordsBranchesAndRestoresRoutesWithoutDuplicatingHistory() {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "filicon-navigation-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)

        model.selectRoute(.agents)
        model.selectRoute(.plugins)
        #expect(model.canGoBack)
        model.goBack()
        #expect(model.route == .agents)
        #expect(model.canGoForward)

        model.selectRoute(.computer)
        #expect(model.route == .computer)
        #expect(!model.canGoForward)
        model.goBack()
        #expect(model.route == .agents)
        model.goForward()
        #expect(model.route == .computer)
    }

    @Test @MainActor func deletingConversationRemovesItsHistoricalDestination() {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "filicon-navigation-delete-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let conversation = Conversation(title: "Temporary")
        model.conversations = [conversation]
        model.selectRoute(.conversation(conversation.id))

        model.deleteConversation(id: conversation.id)

        #expect(!model.navigationHistory.entries.contains(.conversation(conversation.id)))
        #expect(model.route != .conversation(conversation.id))
    }
}
