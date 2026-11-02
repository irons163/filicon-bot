import Foundation
import Combine
import CSQLite
import Testing
@testable import Filicon
import FiliconAppServices
import FiliconDomain

private actor StartupOperationProbe {
    private(set) var calls = 0
    func run(failing: Bool = false) throws {
        calls += 1
        if failing { throw CocoaError(.fileWriteUnknown) }
    }
}

private actor RootRetryGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private var released = false
    func wait() async {
        entered = true
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private final class RootReloadQuotaBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var armed = false
    private var waiting = false
    private var expired = false
    private var failing = false
    private var reconciliations = 0
    var isWaiting: Bool { lock.withLock { waiting } }
    var timedOut: Bool { lock.withLock { expired } }
    var count: Int { lock.withLock { reconciliations } }
    func arm(failing: Bool = false) { lock.withLock { armed = true; self.failing = failing } }
    func open() { release.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let failure: Bool? = lock.withLock {
            guard point == .afterReconcilePersist else { return nil }
            reconciliations += 1
            guard armed else { return nil }
            armed = false; waiting = true
            return failing
        }
        guard let failure else { return }
        if release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
        if failure { throw CocoaError(.fileWriteUnknown) }
    }
}

@Suite("Startup root, quota, and recovery app integration")
@MainActor
struct StartupRecoveryAppIntegrationTests {
    private func eventually(sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw NSError(domain: "StartupRecoveryTestTimeout", code: Int(sourceLocation.line),
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting at \(sourceLocation.fileID):\(sourceLocation.line)"])
    }

    @Test(arguments: [20, 240], ["reload", "retry"])
    func rootRefreshRetainsTheSelectedThreadOutsideItsFirstPage(count: Int, entry: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Selected older root history", messages: (0..<count).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Original selected message \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peers = (0..<55).map {
            Conversation(title: "Newer root peer \($0)", messages: [
                .init(role: .user, text: "Keep complete peer \($0)", createdAt: date)
            ], updatedAt: date.addingTimeInterval(count == 20 ? 1 : Double($0 + 1)))
        }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original] + peers)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.hasMoreConversations)
        await model.loadMoreConversations()
        model.selectRoute(.conversation(original.id))
        let window = Array(original.messages.suffix(min(count, 100)))
        try await eventually {
            model.selectedConversation?.messages == window && !model.loadingMessageHistory.contains(original.id)
        }
        let draft = "Keep the selected older thread's unsent composer"
        model.draft = draft
        var canonical = original
        canonical.title = "Fresh selected metadata outside first page"
        try await store.upsert(canonical, replacingLoadedMessageIDs: [], historyComplete: true, activityAt: date)

        if entry == "reload" { await model.reloadRootWorkspace() }
        else {
            model.retryRootConnection()
            try await eventually { model.rootConnection.phase == .connected }
        }
        let selected = try #require(model.selectedConversation,
            "A valid selected thread must remain visible when it falls outside the root metadata page")
        #expect(selected.id == original.id && model.route == .conversation(original.id))
        #expect(selected.title == canonical.title && selected.messages == window)
        #expect(model.draft == draft)
        #expect(model.selectedConversationHasOlderMessages == (count > 100))
        #expect(model.conversations.count == 51 && model.hasMoreConversations)
        await model.loadMoreConversations()
        #expect(model.conversations.count == 56 && Set(model.conversations.map(\.id)).count == 56)
        #expect(!model.hasMoreConversations && model.selectedConversation?.messages == window)
        let loadedOrder = model.conversations.map(\.id)
        let canonicalOrder = try await store.conversationPage(limit: 100).items.map(\.id)
        #expect(loadedOrder == canonicalOrder, "Retaining the selection must not change keyset order as more metadata arrives")
        if count > 100 {
            await model.loadOlderMessages()
            #expect(model.selectedConversation?.messages == Array(original.messages.suffix(200)))
        }
        let title = "Renamed retained selected history"
        model.renameConversation(id: original.id, title: title)
        try await eventually {
            guard let saved = try? await store.conversation(id: original.id), saved.title == title,
                  let ledger = try? StorageQuotaLedger.live(dataRoot: root) else { return false }
            let record = await ledger.record(scope: "conversation", key: original.id.uuidString)
            let usage = await ledger.usage()
            return record?.generation == 2 && usage.reservationCount == 0
        }
        let saved = try #require(try await store.conversation(id: original.id))
        #expect(saved.messages == original.messages && saved.messageAddressReservations == original.messageAddressReservations)
        for peer in peers { #expect(try await store.conversation(id: peer.id) == peer) }
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @Test(arguments: ["reload", "retry"])
    func rootRefreshReconcilesAMissingSelectionWithoutDiscardingItsDraft(entry: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(title: "Selected deleted history", messages: [
            .init(role: .user, text: "Original accepted input", createdAt: date)
        ], updatedAt: date)
        let peers = (0..<55).map {
            Conversation(title: "Keep peer \($0)", messages: [
                .init(role: .user, text: "Retained peer history \($0)", createdAt: date)
            ], updatedAt: date.addingTimeInterval(Double($0 + 1)))
        }
        let newest = try #require(peers.last)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original] + peers)
        let nextDraft = "The newer peer's own composer"
        let draftURL = root.appending(path: "composer-drafts.json")
        try JSONEncoder().encode([newest.id.uuidString: nextDraft]).write(to: draftURL, options: .atomic)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == newest.id && model.draft == nextDraft)
        await model.loadMoreConversations()
        model.selectRoute(.conversation(original.id))
        try await eventually {
            model.selectedConversation?.messages == original.messages && !model.loadingMessageHistory.contains(original.id)
        }
        let oldDraft = "Preserve this unsent text after the selected row disappears"
        model.draft = oldDraft
        try await store.delete(id: original.id)
        if entry == "reload" { await model.reloadRootWorkspace() }
        else {
            model.retryRootConnection()
            try await eventually { model.rootConnection.phase == .connected }
        }
        #expect(model.selection == newest.id && model.route == .conversation(newest.id))
        #expect(model.selectedConversation?.messages == newest.messages && model.draft == nextDraft)
        #expect(!model.conversations.contains { $0.id == original.id })
        try await eventually {
            guard let data = try? Data(contentsOf: draftURL),
                  let values = try? JSONDecoder().decode([String: String].self, from: data) else { return false }
            return values[original.id.uuidString] == oldDraft && values[newest.id.uuidString] == nextDraft
        }
        for _ in 0..<3 {
            model.goBack()
            #expect(model.selection != original.id && model.route != .conversation(original.id))
        }
        #expect(try await store.conversation(id: original.id) == nil)
        for peer in peers { #expect(try await store.conversation(id: peer.id) == peer) }
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @Test(arguments: ["reload", "retry"])
    func rootRefreshDoesNotTreatUnreadableSelectionAsMissing(entry: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Unreadable selected metadata", messages: (0..<240).map {
            ChatMessage(role: .user, text: "Original protected history \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peers = (0..<55).map {
            Conversation(title: "Healthy newer peer \($0)", messages: [
                .init(role: .user, text: "Keep healthy peer \($0)", createdAt: date)
            ], updatedAt: date.addingTimeInterval(Double($0 + 1)))
        }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original] + peers)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.loadMoreConversations()
        model.selectRoute(.conversation(original.id))
        let window = Array(original.messages.suffix(100))
        try await eventually {
            model.selectedConversation?.messages == window && !model.loadingMessageHistory.contains(original.id)
        }
        let draft = "Keep this composer through metadata read failure"
        model.draft = draft
        let before = model.conversations
        let database = root.appending(path: "conversations.sqlite3")
        try sql("UPDATE conversations SET message_addresses_json='invalid selected metadata' WHERE id='\(original.id.uuidString)'", databaseURL: database)
        if entry == "reload" { await model.reloadRootWorkspace() }
        else {
            model.retryRootConnection()
            try await eventually { model.rootConnection.failureCount == 1 }
        }
        #expect(model.rootConnection.phase == .reconnecting && model.rootConnection.failureCount == 1)
        #expect(model.selection == original.id && model.route == .conversation(original.id))
        #expect(model.conversations == before && model.selectedConversation?.messages == window && model.draft == draft)
        let payload = String(decoding: try JSONEncoder().encode(original.messageAddressReservations), as: UTF8.self)
            .replacingOccurrences(of: "'", with: "''")
        try sql("UPDATE conversations SET message_addresses_json='\(payload)' WHERE id='\(original.id.uuidString)'", databaseURL: database)
        model.retryRootConnection()
        try await eventually { model.rootConnection.phase == .connected }
        #expect(model.rootConnection.failureCount == 0 && model.selection == original.id)
        #expect(model.selectedConversation?.messages == window && model.draft == draft)
        #expect(try await store.conversation(id: original.id) == original)
        for peer in peers { #expect(try await store.conversation(id: peer.id) == peer) }
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @Test(arguments: [20, 240], ["reload", "retry"])
    func rootMetadataRefreshPreservesLoadedHistoryBeforeNativeRename(count: Int, entry: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original root history", messages: (0..<count).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Original accepted message \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Unrelated complete peer", messages: [
            .init(role: .user, text: "Keep accepted peer input", createdAt: date),
            .init(role: .assistant, text: "Keep completed peer reply", createdAt: date)
        ], updatedAt: date.addingTimeInterval(-1))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.rootConnection.phase == .connected && model.selection == original.id)
        let window = try #require(model.selectedConversation).messages
        try #require(window == Array(original.messages.suffix(min(count, 100))))
        #expect(model.selectedConversationHasOlderMessages == (count > 100))

        if entry == "reload" { await model.reloadRootWorkspace() }
        else {
            model.retryRootConnection()
            try await eventually { model.rootConnection.phase == .connected }
        }
        #expect(model.selectedConversation?.messages == window,
            "A metadata-only root page must retain the loaded transcript window")
        await model.loadLatestMessages(for: original.id)
        #expect(model.selectedConversation?.messages == window)
        #expect(model.selectedConversationHasOlderMessages == (count > 100))

        let title = "Renamed after root refresh"
        model.renameConversation(id: original.id, title: title)
        try await eventually {
            guard let saved = try? await store.conversation(id: original.id), saved.title == title,
                  let ledger = try? StorageQuotaLedger.live(dataRoot: root) else { return false }
            let record = await ledger.record(scope: "conversation", key: original.id.uuidString)
            let usage = await ledger.usage()
            return record?.generation == 2 && usage.reservationCount == 0
        }
        let saved = try #require(try await store.conversation(id: original.id))
        #expect(saved.messages == original.messages,
            "Renaming after root refresh must preserve every canonical message, including unseen pages")
        #expect(saved.messageAddressReservations == original.messageAddressReservations)
        #expect(try await store.conversation(id: peer.id) == peer)
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @Test(arguments: [20, 240])
    func rootRefreshEvictsPagingStateForThreadsOutsideTheFirstPage(count: Int) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original older root history", messages: (0..<count).map {
            ChatMessage(role: .user, text: "Retained older input \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peers = (0..<55).map {
            Conversation(title: "Retained newer peer \($0)", messages: [
                .init(role: .user, text: "Keep complete newer history \($0)", createdAt: date)
            ], updatedAt: date.addingTimeInterval(Double($0 + 1)))
        }
        let newest = try #require(peers.last)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original] + peers)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.rootConnection.phase == .connected && model.hasMoreConversations)
        await model.loadMoreConversations()
        model.selectRoute(.conversation(original.id))
        let window = Array(original.messages.suffix(min(count, 100)))
        try await eventually {
            model.selectedConversation?.messages == window && !model.loadingMessageHistory.contains(original.id)
        }
        model.selectRoute(.conversation(newest.id))
        try await eventually {
            model.selectedConversation?.messages == newest.messages && !model.loadingMessageHistory.contains(newest.id)
        }

        await model.reloadRootWorkspace()
        #expect(!model.conversations.contains { $0.id == original.id })
        await model.loadMoreConversations()
        try #require(model.conversations.contains { $0.id == original.id })
        model.selectRoute(.conversation(original.id))
        await model.loadLatestMessages(for: original.id)
        // Native route selection may already own another asynchronous page load.
        try await eventually {
            model.selectedConversation?.messages == window && !model.loadingMessageHistory.contains(original.id)
        }
        #expect(model.selectedConversation?.messages == window,
            "A thread returning through metadata pagination must reload its discarded message window")
        #expect(model.selectedConversationHasOlderMessages == (count > 100))
        if count > 100 {
            await model.loadOlderMessages()
            #expect(model.selectedConversation?.messages == Array(original.messages.suffix(200)))
        }
        #expect(try await store.conversation(id: original.id) == original)
        for peer in peers { #expect(try await store.conversation(id: peer.id) == peer) }
    }

    @Test(arguments: ["reload", "retry"])
    func rootRefreshKeepsUnsavedWindowChangesAndReservedAddresses(entry: String) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original current history", messages: (0..<240).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Original complete message \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Untouched local peer", messages: [
            .init(role: .user, text: "Keep accepted peer history", createdAt: date)
        ], updatedAt: date.addingTimeInterval(-1))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        try #require(model.selection == original.id && model.selectedConversation?.messages.count == 100)
        let index = try #require(model.conversations.firstIndex { $0.id == original.id })
        var current = model.conversations[index]
        let removed = current.messages.removeFirst()
        current.messages[0].text = "Unsaved local correction"
        current.messages.append(.init(role: .assistant, text: "Unsaved streaming reply", createdAt: date.addingTimeInterval(240),
                                      deliveryStatus: .streaming, reasoningText: "Retain current reasoning"))
        DirectMessageAddressing.assignMissing(in: &current)
        model.conversations[index] = current
        var metadata = original
        metadata.title = "Fresh canonical metadata"
        try await store.upsert(metadata, replacingLoadedMessageIDs: [], historyComplete: true, activityAt: date)

        if entry == "reload" { await model.reloadRootWorkspace() }
        else {
            model.retryRootConnection()
            try await eventually { model.rootConnection.phase == .connected }
        }
        #expect(model.selectedConversation?.title == metadata.title)
        #expect(model.selectedConversation?.messages == current.messages)
        #expect(model.selectedConversation?.messageAddressReservations == current.messageAddressReservations)
        #expect(try await store.conversation(id: original.id)?.messages == original.messages,
            "Refreshing metadata must not persist local edits or the private streaming reply")

        let expected = Array(original.messages.prefix(140)) + current.messages
        try await model.loadAllMessages(for: original.id)
        #expect(model.selectedConversation?.messages == expected)
        #expect(!model.selectedConversationHasOlderMessages)
        let title = "Renamed with current local history"
        model.renameConversation(id: original.id, title: title)
        do {
            try await eventually {
                guard let saved = try? await store.conversation(id: original.id), saved.title == title,
                      let ledger = try? StorageQuotaLedger.live(dataRoot: root) else { return false }
                let record = await ledger.record(scope: "conversation", key: original.id.uuidString)
                let usage = await ledger.usage()
                return record?.generation == 2 && usage.reservationCount == 0
            }
        } catch {
            let saved = try await store.conversation(id: original.id)
            let ledger = try StorageQuotaLedger.live(dataRoot: root)
            let record = await ledger.record(scope: "conversation", key: original.id.uuidString)
            let usage = await ledger.usage()
            Issue.record("Refresh save: title=\(saved?.title ?? "nil"), messages=\(saved?.messages.count ?? -1), generation=\(record?.generation.description ?? "nil"), reservations=\(usage.reservationCount), appError=\(model.errorMessage ?? "nil")")
            throw error
        }
        let saved = try #require(try await store.conversation(id: original.id))
        #expect(saved.messages == expected)
        #expect(!saved.messages.contains { $0.id == removed.id })
        #expect(saved.messageAddressReservations == current.messageAddressReservations)
        #expect(saved.messageAddressReservations[removed.id.uuidString] == original.messageAddressReservations[removed.id.uuidString])
        #expect(try await store.conversation(id: peer.id) == peer)
        #expect(model.quotaUsage?.reservationCount == 0)
    }

    @Test func completingHistoryDoesNotAuthorizeLaterExternalMessagesForDeletion() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Existing", messages: (0..<140).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Existing \($0)", createdAt: date.addingTimeInterval(Double($0)))
        }, updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let index = try #require(model.conversations.firstIndex { $0.id == original.id })
        let locallyRemoved = model.conversations[index].messages.removeFirst()
        try await model.loadAllMessages(for: original.id)

        var external = try #require(try await store.conversation(id: original.id))
        let loaded = Set(external.messages.map(\.id))
        let added = ChatMessage(role: .user, text: "Later external message", createdAt: date.addingTimeInterval(141))
        external.messages.append(added)
        try await store.upsert(external, replacingLoadedMessageIDs: loaded, historyComplete: true)
        try #require(model.errorMessage == nil)
        model.renameConversation(id: original.id, title: "Stale rename")
        try await eventually { model.errorMessage != nil }
        let saved = try #require(try await store.conversation(id: original.id))
        #expect(saved.title == original.title)
        #expect(saved.messages == external.messages)
        #expect(saved.messages.contains { $0.id == locallyRemoved.id })
        #expect(saved.messages.contains { $0.id == added.id })
        #expect(!model.conversations[index].messages.contains { $0.id == locallyRemoved.id })
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await ledger.usage().reservationCount == 0)
    }

    @Test(arguments: [("reload", false), ("reload", true), ("retry", false)], [("reload", false), ("retry", false), ("reload", true), ("retry", true)])
    func connectedReloadAndRetryShareOneFlight(entry: (String, Bool), repetition: (String, Bool)) async throws {
        let firstEntry = entry.0, repeatedEntry = repetition.0, fails = repetition.1
        let root = try temporaryDirectory(), barrier = RootReloadQuotaBarrier()
        defer { barrier.open(); try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Retained reload target", messages: [
            .init(role: .user, text: "Original accepted input", createdAt: date),
            .init(role: .assistant, text: "Original completed reply", createdAt: date)
        ], updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Retained reload peer", messages: [.init(role: .user, text: "Keep peer history", createdAt: date)], updatedAt: date)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer])
        let seed = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await seed.reconcileQuota()
        let ledgerURL = root.appending(path: "quota/storage-quota-v1.json"), authority = try Data(contentsOf: ledgerURL)
        try Data("Retain unavailable reload authority".utf8).write(to: ledgerURL)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        try #require(model.rootConnection.phase == .connected && model.quotaUsage == nil)
        try authority.write(to: ledgerURL)
        var phases: [WorkspaceRootConnectionPhase] = []
        let observation = model.$rootConnection.map(\.phase).removeDuplicates().sink { phases.append($0) }
        defer { observation.cancel() }
        barrier.arm(failing: fails)
        let first = Task {
            if firstEntry == "reload" { await model.reloadRootWorkspace() }
            else { model.retryRootConnection() }
        }
        try await eventually { barrier.isWaiting }
        if entry.1 { first.cancel() }
        for _ in 0..<3 {
            if repeatedEntry == "reload" { await model.reloadRootWorkspace() }
            else { model.retryRootConnection() }
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(model.rootConnection.phase == .reconnecting,
            "A second entry must join the connected reload instead of starting another root read")
        #expect(barrier.count == 1 && model.quotaUsage == nil)
        barrier.open()
        await first.value
        if fails {
            try await eventually { model.rootConnection.failureCount == 1 }
            #expect(model.rootConnection.phase == .reconnecting && model.quotaUsage == nil)
            #expect(!phases.contains(.loading) && barrier.count == 1)
            #expect(try await store.conversation(id: original.id) == original)
            #expect(try await store.conversation(id: peer.id) == peer)
            model.retryRootConnection()
        }
        try await eventually { model.rootConnection.phase == .connected }
        #expect(!barrier.timedOut && model.quotaUsage != nil)
        if !fails { #expect(!phases.contains(.loading)) }
        #expect(barrier.count == (fails ? 2 : 1))
        let expectedFlights = repeatedEntry == "reload" ? 2 : 1
        #expect(phases.filter { $0 == .reconnecting }.count == expectedFlights)
        #expect(phases.filter { $0 == .connected }.count == expectedFlights + 1)
        let saved = try await store.conversation(id: original.id), savedPeer = try await store.conversation(id: peer.id)
        #expect(saved == original && savedPeer == peer)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await ledger.record(scope: "conversation", key: original.id.uuidString) != nil)
        #expect(await ledger.record(scope: "conversation", key: peer.id.uuidString) != nil)
        #expect(await ledger.usage().reservationCount == 0)
    }

    private func sql(_ statement: String, databaseURL: URL) throws {
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK)
    }

    @Test(arguments: [false, true])
    func repairedDeletionBootstrapDrainsQueuedReloadWithoutWaitingOnItself(bound: Bool) async throws {
        let root = try temporaryDirectory(), barrier = RootReloadQuotaBarrier()
        defer { barrier.open(); try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Original bootstrap deletion", messages: [.init(role: .user, text: "Keep original pending history", createdAt: date)], updatedAt: date)
        if bound { original.agentBinding = .init(accountID: "local", agentID: UUID()) }
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Original bootstrap peer", messages: [.init(role: .user, text: "Keep complete peer history", createdAt: date)], updatedAt: date)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer])
        let seed = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await seed.reconcileQuota()
        let intent = PendingConversationDeletion(id: original.id, title: original.title, binding: original.agentBinding)
        try await store.enqueueDeletion(intent)
        let database = root.appending(path: "conversations.sqlite3")
        try sql("UPDATE pending_conversation_deletions SET payload_json='invalid preserved intent'", databaseURL: database)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        #expect(model.rootConnection.phase == .unreachable && barrier.count == 0)
        #expect(try await store.conversation(id: original.id) == original)
        let payload = String(decoding: try JSONEncoder().encode(intent), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
        try sql("UPDATE pending_conversation_deletions SET payload_json='\(payload)'", databaseURL: database)
        barrier.arm()
        model.retryRootConnection()
        try await eventually { barrier.isWaiting }
        await model.reloadRootWorkspace()
        barrier.open()
        try await eventually { model.rootConnection.phase == .connected }
        #expect(!barrier.timedOut && barrier.count == 1)
        #expect(!model.conversations.contains { $0.id == original.id })
        #expect(model.conversationDeletionFailures.map(\.id) == [original.id])
        #expect(try await store.pendingDeletions() == [intent])
        #expect(try await store.conversation(id: original.id) == original)
        #expect(try await store.conversation(id: peer.id) == peer)
        model.retryConversationDeletion(id: original.id)
        try await eventually { model.conversationDeletionFailures.isEmpty }
        #expect(try await store.pendingDeletions().isEmpty)
        #expect(try await store.conversation(id: original.id) == nil)
        #expect(try await store.conversation(id: peer.id) == peer)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await ledger.record(scope: "conversation", key: original.id.uuidString) == nil)
        #expect(await ledger.record(scope: "conversation", key: peer.id.uuidString) != nil)
        #expect(await ledger.usage().reservationCount == 0)
        model.retryRootConnection()
        try await eventually { model.rootConnection.phase == .connected }
    }

    @Test(arguments: ["invalidate", "account"], [false, true])
    func cancelledRootRetryCannotReleaseTheReplacementRetry(invalidation: String, oldFails: Bool) async throws {
        let resilience = WorkspaceRootResilience(), oldGate = RootRetryGate(), replacementGate = RootRetryGate()
        defer { Task { await oldGate.open(); await replacementGate.open() } }
        var oldFinished = false, replacementFinished = false, unexpectedCalls = 0, finalCalls = 0
        resilience.retry { ticket in
            await oldGate.wait()
            if oldFails { resilience.fail(CocoaError(.fileReadUnknown), ticket: ticket) }
            else { _ = resilience.succeed(ticket: ticket) }
            oldFinished = true
        }
        try await eventually { await oldGate.entered }
        if invalidation == "account" { resilience.updateAccountGeneration(2) }
        else { resilience.invalidate() }
        resilience.retry { ticket in
            await replacementGate.wait()
            _ = resilience.succeed(ticket: ticket)
            replacementFinished = true
        }
        try await eventually { await replacementGate.entered }
        let replacementState = resilience.connection
        await oldGate.open()
        try await eventually { oldFinished }
        #expect(resilience.connection == replacementState && resilience.connection.failureCount == 0)
        resilience.retry { _ in unexpectedCalls += 1 }
        try await Task.sleep(for: .milliseconds(30))
        #expect(unexpectedCalls == 0, "A cancelled predecessor must not release its successor's retry slot")
        #expect(!replacementFinished)
        await replacementGate.open()
        try await eventually { replacementFinished }
        #expect(resilience.connection.phase == .connected)
        resilience.retry { _ in finalCalls += 1 }
        try await eventually { finalCalls == 1 }
    }

    @Test(arguments: [[0, 1], [1, 0]], [false, true])
    func severalCancelledRootRetriesCannotReleaseNewestOperation(order: [Int], newestFails: Bool) async throws {
        let resilience = WorkspaceRootResilience(), gates = (0..<3).map { _ in RootRetryGate() }
        defer { Task { for gate in gates { await gate.open() } } }
        var finished: Set<Int> = [], unexpectedCalls = 0, newestConsumedReload = false
        for index in 0..<3 {
            if index > 0 { resilience.updateAccountGeneration(UInt64(index + 1)) }
            let gate = gates[index]
            resilience.retry { ticket in
                await gate.wait()
                if index == 0 || (index == 2 && newestFails) {
                    resilience.fail(CocoaError(.fileReadUnknown), ticket: ticket)
                } else {
                    let consumed = resilience.succeed(ticket: ticket)
                    if index == 2 { newestConsumedReload = consumed }
                    else { #expect(!consumed) }
                }
                finished.insert(index)
            }
            try await eventually { await gate.entered }
        }
        resilience.queueReload()
        let newestState = resilience.connection
        for index in order {
            await gates[index].open()
            try await eventually { finished.contains(index) }
            #expect(resilience.connection == newestState && resilience.hasQueuedReload)
            resilience.retry { _ in unexpectedCalls += 1 }
            try await Task.sleep(for: .milliseconds(20))
            #expect(unexpectedCalls == 0)
        }
        #expect(!finished.contains(2))
        await gates[2].open()
        try await eventually { finished.contains(2) }
        #expect(resilience.connection.failureCount == (newestFails ? 1 : 0))
        #expect(resilience.connection.phase == (newestFails ? .unreachable : .connected))
        #expect(resilience.hasQueuedReload == newestFails && newestConsumedReload == !newestFails)
        var nextFinished = false
        resilience.retry { ticket in
            #expect(resilience.succeed(ticket: ticket) == newestFails)
            nextFinished = true
        }
        try await eventually { nextFinished }
        #expect(resilience.connection.phase == .connected && resilience.connection.failureCount == 0)
        #expect(!resilience.hasQueuedReload)
    }

    private func temporaryDirectory(_ name: String = UUID().uuidString) throws -> URL {
        // macOS exposes /var as a symlink; use the package's build directory so
        // these fixtures genuinely satisfy the production no-symlink policy.
        let value = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appending(path: ".build/filicon-startup-tests", directoryHint: .isDirectory)
            .appending(path: "filicon-startup-\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }

    @Test func explicitOverrideIsSettledBeforeModelStoresAndAllPathsShareIt() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let override = home.appending(path: "Explicit Root", directoryHint: .isDirectory)
        let context = try AppStartupContext.production(
            environment: ["FILICON_DATA_ROOT": override.path],
            bundleURL: home.appending(path: "Filicon.app"), homeDirectory: home
        )
        #expect(context.root == override.standardizedFileURL)
        #expect(context.settlement.reason == .dataRootOverride)
        let model = AppModel(startupContext: context, bootstrapImmediately: false)
        #expect(model.dataRoot == context.root)
        #expect(model.startupStorePaths.allSatisfy { $0.standardizedFileURL.path.hasPrefix(context.root.path + "/") })
        #expect(model.startupStorePaths.contains(context.root.appending(path: "conversations.json")))
        #expect(model.startupStorePaths.contains(context.root.appending(path: "quota")))
    }

    @Test func unsafeOverrideFallsBackWithObservableWarningWithoutCredentials() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let context = try AppStartupContext.production(
            environment: ["FILICON_DATA_ROOT": "relative/../secret?token=value"],
            bundleURL: home.appending(path: "Filicon.app"), homeDirectory: home
        )
        #expect(context.root.path.hasPrefix(home.path))
        #expect(context.warning?.contains("ignored") == true)
        #expect(!context.root.absoluteString.contains("token=value"))
    }

    @Test(arguments: ["Filicon.app", "DerivedData/Build/Products/Debug/Filicon"])
    func packagedAndXcodeLaunchesUseOnlyFiliconDirectory(bundlePath: String) throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let foreign = home.appending(path: ".cursor/sand")
        let canonical = home.appending(path: "Library/Application Support/Filicon")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: canonical, withIntermediateDirectories: true)
        let oldData = Data("do not read or move this data".utf8)
        try oldData.write(to: foreign.appending(path: "settings.json"))
        // Even a live foreign host must not change which Filicon directory opens.
        try Data("\(ProcessInfo.processInfo.processIdentifier)".utf8).write(to: foreign.appending(path: "host.lock"))
        let existing = Data("existing Filicon data".utf8)
        try existing.write(to: canonical.appending(path: "conversations.sqlite3"))
        let context = try AppStartupContext.production(environment: [:], bundleURL: home.appending(path: bundlePath), homeDirectory: home)
        #expect(context.root.path == canonical.path)
        #expect(context.settlement.route == .canonical)
        #expect(context.warning == nil)
        #expect(try Data(contentsOf: canonical.appending(path: "conversations.sqlite3")) == existing)
        #expect(try Data(contentsOf: foreign.appending(path: "settings.json")) == oldData)
        #expect(!FileManager.default.fileExists(atPath: foreign.appending(path: StartupDataRootSettler.markerFilename).path))
        #expect(!FileManager.default.fileExists(atPath: canonical.appending(path: "settings.json").path))
    }

    @Test func freshStartupIgnoresForeignSymlink() throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let foreign = home.appending(path: ".cursor")
        let target = home.appending(path: "OtherApp")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: foreign, withDestinationURL: target)
        let context = try AppStartupContext.production(environment: [:], homeDirectory: home)
        #expect(context.settlement.reason == .canonicalFresh)
        #expect(context.root.path == home.appending(path: "Library/Application Support/Filicon").path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    @Test(arguments: ["root", "parent", "marker"])
    func unsafeCanonicalPathStopsBeforeConstructingStores(location: String) throws {
        let home = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: home) }
        let canonical = home.appending(path: "Library/Application Support/Filicon")
        let target = home.appending(path: "untouched")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link: URL
        if location == "root" { link = canonical }
        else if location == "parent" { link = canonical.deletingLastPathComponent() }
        else { link = canonical.appending(path: StartupDataRootSettler.markerFilename) }
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let launch = FiliconLaunchState {
            try AppStartupContext.production(environment: [:], homeDirectory: home)
        }
        #expect(launch.model == nil)
        #expect(launch.failure != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".cursor").path))
    }

    @Test func quotaWriterReconcilesReservesCommitsAndRollsBackFailedWrite() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let writer = AppQuotaWriter(ledger: ledger)
        let probe = StartupOperationProbe()
        let initial = StorageQuotaRecord(scope: "state", key: "settings.json", byteCount: 4, generation: 1)
        let usage = try await writer.reconcile([initial])
        #expect(usage.committedBytes == 4)
        _ = try await writer.perform(scope: "state", key: "settings.json", data: Data(repeating: 1, count: 8)) {
            try await probe.run()
        }
        #expect(await ledger.record(scope: "state", key: "settings.json")?.byteCount == 8)
        await #expect(throws: (any Error).self) {
            _ = try await writer.perform(scope: "state", key: "failed.json", data: Data(repeating: 2, count: 7)) {
                try await probe.run(failing: true)
            }
        }
        #expect(await ledger.record(scope: "state", key: "failed.json") == nil)
        #expect(await ledger.usage().reservationCount == 0)
    }

    @Test func attachmentQuotaHookEnforcesRecordAndAppLimits() throws {
        let empty = AttachmentStorageUsage(activeBytes: 0, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 0)
        #expect(throws: Never.self) { try AppModel.checkAttachmentQuota(usage: empty, requested: 8 * 1_024 * 1_024) }
        #expect(throws: StorageQuotaError.self) { try AppModel.checkAttachmentQuota(usage: empty, requested: 8 * 1_024 * 1_024 + 1) }
        let nearlyFull = AttachmentStorageUsage(activeBytes: 255 * 1_024 * 1_024, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 1)
        #expect(throws: StorageQuotaError.self) { try AppModel.checkAttachmentQuota(usage: nearlyFull, requested: 2 * 1_024 * 1_024) }
    }

    @Test func persistenceRecoveryReportSurfacesAsBannerAndDiagnosticsAreBounded() async throws {
        let root = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let original = Data("not a database and must survive".utf8)
        try original.write(to: root.appending(path: "conversations.sqlite3"))
        let context = try AppStartupContext.isolated(root: root)
        let model = AppModel(startupContext: context, bootstrapImmediately: false)
        await model.refreshPersistenceRecoveryStatus()
        let report = try #require(model.persistenceRecoveryReport)
        #expect(report.kind == .freshDatabase)
        #expect(model.startupBanner == report.summary)
        let quarantine = URL(fileURLWithPath: try #require(report.quarantineDirectory)).appending(path: "conversations.sqlite3")
        #expect(try Data(contentsOf: quarantine) == original)
        #expect(model.rootDiagnostics(limit: 100).count <= 100)
        #expect(model.rootDiagnostics().count <= 4_096)
    }

    @Test func rootResilienceFencesStaleGenerationQueuesReloadAndSingleFlightsRetry() async throws {
        let resilience = WorkspaceRootResilience()
        let first = resilience.begin()
        resilience.invalidate()
        resilience.fail(CocoaError(.fileReadUnknown), ticket: first)
        #expect(resilience.connection.failureCount == 0)
        let accountTicket = resilience.begin(accountGeneration: 7)
        resilience.updateAccountGeneration(8)
        #expect(!resilience.succeed(ticket: accountTicket))
        resilience.queueReload()
        let current = resilience.begin(accountGeneration: 8)
        #expect(resilience.succeed(ticket: current))
        #expect(resilience.connection.phase == .connected)

        let probe = StartupOperationProbe()
        resilience.retry { _ in try? await probe.run() }
        resilience.retry { _ in try? await probe.run() }
        for _ in 0..<100 where await probe.calls == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await probe.calls == 1)
    }
}
