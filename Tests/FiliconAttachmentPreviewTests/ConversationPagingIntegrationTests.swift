import Foundation
import Testing
import FiliconDomain
import FiliconAppServices
import FiliconPersistence
import CSQLite

@Suite("ConversationStore paged app integration")
struct ConversationPagingIntegrationTests {
    @Test(arguments: ["target-message", "unrelated-message", "target-metadata", "unrelated-metadata"])
    func exactMetadataLookupDoesNotDecodeMessageHistoryOrUnrelatedRows(corruption: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FiliconMetadataLookup-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        var original = Conversation(title: "Exact hidden metadata", messages: (0..<125).map {
            ChatMessage(role: .user, text: "Retained exact input \($0)", createdAt: date)
        }, updatedAt: date, hiddenAt: date.addingTimeInterval(1))
        original.agentBinding = .init(accountID: "exact-metadata-owner", agentID: UUID())
        DirectMessageAddressing.assignMissing(in: &original)
        let peer = Conversation(title: "Unrelated metadata", messages: [.init(role: .user, text: "Keep unrelated input", createdAt: date)], updatedAt: date)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, peer])
        var expected = original
        expected.messages = []
        #expect(try await store.conversationMetadata(id: original.id) == expected)
        var database: OpaquePointer?
        try #require(sqlite3_open_v2(root.appending(path: "conversations.sqlite3").path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(database) }
        let metadata = corruption.hasSuffix("metadata"), target = corruption.hasPrefix("target")
        let table = metadata ? "conversations" : "messages"
        let field = metadata ? "message_addresses_json" : "attachments_json"
        let id = metadata ? (target ? original.id : peer.id) : try #require((target ? original.messages : peer.messages).first?.id)
        let invalid = "invalid retained metadata fixture"
        try #require(sqlite3_exec(database, "UPDATE \(table) SET \(field)='\(invalid)' WHERE id='\(id.uuidString)'", nil, nil, nil) == SQLITE_OK)
        let error = PersistenceError.invalidData(table: table, row: id.uuidString, field: field)
        if corruption == "target-metadata" {
            await #expect(throws: error) { _ = try await store.conversationMetadata(id: original.id) }
        } else { #expect(try await store.conversationMetadata(id: original.id) == expected) }
        #expect(try await store.conversationMetadata(id: UUID()) == nil)
        if target {
            await #expect(throws: error) { _ = try await store.conversation(id: original.id) }
        } else {
            #expect(try await store.conversation(id: original.id) == original)
            #expect(try await store.messagePage(conversationID: original.id, limit: 100).items.count == 100)
        }
        #expect(try await store.conversation(id: UUID()) == nil)
        // The all-conversations snapshot must still report corruption anywhere.
        await #expect(throws: error) { _ = try await store.load() }
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(database, "SELECT \(field) FROM \(table) WHERE id='\(id.uuidString)'", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        let raw = try #require(sqlite3_column_text(statement, 0))
        #expect(String(cString: raw) == invalid, "Metadata lookup must not repair or replace the retained corrupt bytes")
    }

    @Test func metadataBootstrapAndMessageWindowsStayBounded() async throws {
        let root = FileManager.default.temporaryDirectory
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
        let root = FileManager.default.temporaryDirectory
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
