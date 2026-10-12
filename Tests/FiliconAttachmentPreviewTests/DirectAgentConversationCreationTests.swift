import CustomDump
import CSQLite
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import Foundation
import Testing
@testable import Filicon

/// Pause only the requested sidebar reservation, after the real quota writer
/// has persisted it and before the real agent service's synchronous save.
private final class ManualSidebarReservationBarrier: @unchecked Sendable {
    private struct Ledger: Decodable {
        let reservations: [UUID: StorageQuotaReservation]
    }
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private let ledgerURL: URL
    private var key: String?
    private var entered = false
    private var expired = false
    init(root: URL) { ledgerURL = root.appending(path: "quota/storage-quota-v1.json") }
    var isWaiting: Bool { lock.withLock { entered } }
    var timedOut: Bool { lock.withLock { expired } }
    func arm(conversationID: UUID) { lock.withLock { key = "sidebar-local-\(conversationID)" } }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let shouldWait = try lock.withLock {
            guard point == .afterReservationPersist, let key else { return false }
            let ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: ledgerURL))
            guard ledger.reservations.values.contains(where: { $0.record.scope == "workflow" && $0.record.key == key }) else { return false }
            self.key = nil; entered = true
            return true
        }
        if shouldWait, release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expired = true }
            throw CocoaError(.fileWriteUnknown)
        }
    }
    func open() { release.signal() }
}

@Suite("Create bound direct conversations") @MainActor
struct DirectAgentConversationCreationTests {
    @Test(arguments: ["account-binding-aba", "agent-binding-aba", "legacy-hide-aba", "rename", "duplicate", "messages", "cancel", "delete"], [false, true])
    func manualSidebarVisibilityRevokesChangedOwnerBeforeSaving(mode: String, hidden: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-manual-sidebar-fence-\(UUID())")
        let gate = ManualSidebarReservationBarrier(root: root)
        defer { gate.open(); try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: { try gate.inject($0) })
        await model.bootstrap()
        let agent = try #require(await model.createAgent(name: "Needle", summary: "", instructions: "Keep private",
            providerID: "fake", modelID: "fake-stream"))
        let peer = try #require(await model.createAgent(name: "Peer", summary: "", instructions: "Other private instructions",
            providerID: "fake", modelID: "fake-stream"))
        let id = try #require(await model.addConversation(agentID: agent.id))
        let duplicateID: UUID?
        if mode == "duplicate" { duplicateID = try #require(await model.addConversation(agentID: agent.id)) }
        else { duplicateID = nil }
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: id, hidden: true)) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = try #require(try await store.conversation(id: id))
        let duplicate: Conversation?
        if let duplicateID { duplicate = try await store.conversation(id: duplicateID) }
        else { duplicate = nil }
        let previousVisibility = model.agentSidebarVisibility
        let profiles = model.agents
        let originalAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let durableProfiles = await originalAgents.currentSnapshot().agents
        gate.arm(conversationID: id)
        let save = Task { await model.saveBoundConversationVisibility(id: id, hidden: hidden) }
        defer { save.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate.isWaiting)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        switch mode {
        case "account-binding-aba", "agent-binding-aba":
            model.conversations[index].agentBinding = .init(accountID: mode == "account-binding-aba" ? "other" : "local",
                agentID: mode == "agent-binding-aba" ? peer.id : agent.id)
            model.conversations[index].agentBinding = original.agentBinding
        case "legacy-hide-aba":
            model.conversations[index].hiddenAt = Date(timeIntervalSince1970: 200)
            model.conversations[index].hiddenAt = original.hiddenAt
        case "rename": model.conversations[index].title = "Renamed while saving"
        case "messages": model.conversations[index].messages.append(.init(role: .user, text: "Keep the new message"))
        case "cancel": save.cancel()
        case "delete": model.deleteConversation(id: id)
        default: break
        }
        let beforeResume = model.conversations.first(where: { $0.id == id })
        gate.open()
        let success = ["rename", "duplicate", "messages"].contains(mode)
        let result = await save.value
        expectNoDifference(result, success)
        expectNoDifference(gate.timedOut, false)
        expectNoDifference(model.conversations.first(where: { $0.id == id }), beforeResume)
        expectNoDifference(model.agents, profiles)
        if mode == "delete" {
            let deadline = ContinuousClock.now + .seconds(5)
            while try await store.conversation(id: id) != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let savedChat = try await store.conversation(id: id)
        expectNoDifference(savedChat, mode == "delete" ? nil : original)
        if let duplicateID {
            let savedDuplicate = try await store.conversation(id: duplicateID)
            expectNoDifference(savedDuplicate, duplicate)
            #expect(model.visibleConversations.contains(where: { $0.id == duplicateID }))
        }
        if !success { expectNoDifference(model.agentSidebarVisibility, previousVisibility) }
        else { expectNoDifference(model.hiddenConversations.contains(where: { $0.id == id }), hidden) }
        let reopenedAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let durable = await reopenedAgents.currentSnapshot()
        expectNoDifference(durable.agents, durableProfiles)
        expectNoDifference(durable.sidebarVisibility, model.agentSidebarVisibility)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
        // Revocation must not leave the per-chat busy marker or poison a new
        // explicit human action once the original owner is restored.
        if !success, mode != "delete" {
            #expect(await model.saveBoundConversationVisibility(id: id, hidden: hidden))
        }
    }

    @Test(arguments: ["success", "disk", "foreign", "archived"])
    func manualSidebarVisibilityIsDurableAndSharedWithSearch(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-sidebar-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let agent = try #require(await model.createAgent(name: "Needle", summary: "", instructions: "",
            providerID: "fake", modelID: "fake-stream"))
        let id = try #require(await model.addConversation(agentID: agent.id))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let before = try #require(try await store.conversation(id: id))
        if mode == "foreign" {
            let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
            model.conversations[index].agentBinding = .init(accountID: "other", agentID: agent.id)
        }
        let file = root.appending(path: "agents.json"), backup = root.appending(path: "agents-backup.json")
        if mode == "disk" {
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        let saved = await model.saveBoundConversationVisibility(id: id, hidden: true)
        let success = mode == "success" || mode == "archived"
        expectNoDifference(saved, success)
        expectNoDifference(model.hiddenConversations.contains(where: { $0.id == id }), success)
        expectNoDifference(model.visibleConversations.contains(where: { $0.id == id }), !success)
        let unchanged = try await store.conversation(id: id)
        expectNoDifference(unchanged, before)
        if !success { return }
        // A queued observer snapshot must not undo the newer durable save.
        model.updateSidebarVisibility(.init(revision: 0, agents: [], subagents: []))
        #expect(model.hiddenConversations.contains(where: { $0.id == id }))
        model.searchQuery = "Needle"
        model.globalSearchTab = .conversations
        await model.performGlobalSearch()
        #expect(!model.searchResults.contains(where: { $0.id == id }))
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        #expect(reopened.hiddenConversations.contains(where: { $0.id == id }))
        if mode == "archived" { await reopened.archiveAgent(id: agent.id) }
        #expect(await reopened.saveBoundConversationVisibility(id: id, hidden: false))
        #expect(reopened.visibleConversations.contains(where: { $0.id == id }))
        reopened.searchQuery = "Needle"
        reopened.globalSearchTab = .conversations
        await reopened.performGlobalSearch()
        #expect(reopened.searchResults.contains(where: { $0.id == id }))
        expectNoDifference(reopened.agents.first(where: { $0.id == agent.id })?.notifyOnAgentUpdates, true)
        expectNoDifference(reopened.agents.first(where: { $0.id == agent.id })?.archivedAt != nil, mode == "archived")
    }

    @Test(arguments: ["success", "write-failure", "archived", "foreign", "running"])
    func syncUsesLiveAgentWithoutChangingIdentityOrHistory(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-bound-sync-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        var agent = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "",
            providerID: "fake", modelID: "fake-stream"))
        let id = try #require(await model.addConversation(agentID: agent.id))
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].messages = [.init(role: .user, text: "Keep this history",
            createdAt: Date(timeIntervalSince1970: 1000))]
        DirectMessageAddressing.assignMissing(in: &model.conversations[ci])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[ci], replacingLoadedMessageIDs: [], historyComplete: true)
        let binding = model.conversations[ci].agentBinding
        let before = model.conversations[ci]
        agent.modelID = "updated-model"
        #expect(await model.updateAgent(agent))
        if mode == "archived" { await model.archiveAgent(id: agent.id) }
        if mode == "foreign" { model.conversations[ci].agentBinding = .init(accountID: "other", agentID: agent.id) }
        if mode == "running" { model.running.insert(id) }
        var database: OpaquePointer?
        defer { if let database { sqlite3_close(database) } }
        if mode == "write-failure" {
            #expect(sqlite3_open(root.appending(path: "conversations.sqlite3").path, &database) == SQLITE_OK)
            #expect(sqlite3_exec(database, "CREATE TRIGGER reject_sync BEFORE UPDATE ON conversations BEGIN SELECT RAISE(ABORT, 'test sync failure'); END", nil, nil, nil) == SQLITE_OK)
        }
        let snapshot = model.conversations[ci]
        let synced = await model.syncAgentModel(conversationID: id)
        expectNoDifference(synced, mode == "success")
        var expected = snapshot
        if mode == "success" { expected.modelID = "updated-model" }
        expectNoDifference(model.conversations[ci], expected)
        expectNoDifference(model.synchronizingAgentConversations, [])
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.agentBinding, binding)
        expectNoDifference(saved.messages, before.messages)
        expectNoDifference(saved.modelID, mode == "success" ? "updated-model" : before.modelID)
    }

    @Test func failedDatabaseWriteDoesNotOpenPhantomChat() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-bound-save-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let agent = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "",
            providerID: "fake", modelID: "fake-stream"))
        var database: OpaquePointer?
        #expect(sqlite3_open(root.appending(path: "conversations.sqlite3").path, &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        #expect(sqlite3_exec(database, "CREATE TRIGGER reject_test_insert BEFORE INSERT ON conversations BEGIN SELECT RAISE(ABORT, 'test write failure'); END", nil, nil, nil) == SQLITE_OK)
        let before = model.conversations
        let selection = model.selection
        let result = await model.addConversation(agentID: agent.id)
        expectNoDifference(result, nil)
        expectNoDifference(model.conversations, before)
        expectNoDifference(model.selection, selection)
        expectNoDifference(model.isCreatingAgentConversation, false)
        #expect(model.errorMessage != nil)
    }

    @Test func createsDurableBoundHistoryWithoutRepurposingExistingChat() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-create-bound-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let original = try #require(model.selectedConversation)
        let agent = try #require(await model.createAgent(name: "Designer", summary: "Design",
            instructions: "Check contrast", providerID: "fake", modelID: "fake-stream"))
        let id = UUID(uuidString: "40000000-0000-0000-0000-000000000001")!
        let created = await model.addConversation(agentID: agent.id, id: id, now: Date(timeIntervalSince1970: 1000))
        expectNoDifference(created, id)
        expectNoDifference(model.selection, id)
        expectNoDifference(model.conversations.first(where: { $0.id == original.id }), original)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.agentBinding, .init(accountID: "local", agentID: agent.id))
        expectNoDifference(saved.title, "Designer")
        expectNoDifference(saved.messages, [])
        expectNoDifference(saved.providerID, agent.providerID)
        expectNoDifference(saved.modelID, agent.modelID)
        expectNoDifference(saved.updatedAt, Date(timeIntervalSince1970: 1000))
        // Generic model controls cannot silently detach or override this identity.
        let beforeModelChange = model.conversations
        model.updateRoute(providerID: "other", modelID: "other")
        expectNoDifference(model.conversations, beforeModelChange)
        expectNoDifference(model.isCreatingAgentConversation, false)
    }

    @Test(arguments: [false, true])
    func missingOrArchivedAgentDoesNotCreateOrNavigate(archived: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-reject-bound-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let agent = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "",
            providerID: "fake", modelID: "fake-stream"))
        if archived { await model.archiveAgent(id: agent.id) }
        let before = model.conversations
        let selection = model.selection
        let id = UUID(uuidString: "40000000-0000-0000-0000-000000000002")!
        let result = await model.addConversation(agentID: archived ? agent.id : id, id: id)
        expectNoDifference(result, nil)
        expectNoDifference(model.conversations, before)
        expectNoDifference(model.selection, selection)
        expectNoDifference(model.isCreatingAgentConversation, false)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try await store.conversation(id: id)
        expectNoDifference(saved, nil)
    }
}
