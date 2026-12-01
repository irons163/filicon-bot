import Foundation
import Testing
import FiliconDomain
import FiliconPersistence
import FiliconAppServices
import CSQLite
import CustomDump

@Test func remoteGallerySQLiteMigrationAndPaging() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "gallery.sqlite3")
    let gallery = try RemoteImageGallery(images: [RemoteAttachmentReference(url: "https://example.com/a", alt: "A"),
        RemoteAttachmentReference(url: "https://example.com/b?sig=x%2By", alt: "B")])
    let layout = try ImageGalleryLayout(items: gallery.images.map(ImageGalleryLayout.Item.remote))
    let conversation = Conversation(messages: [.init(role: .user, text: "Compare"),
        .init(role: .assistant, text: "Here are both", remoteImages: gallery, imageGalleryLayout: layout)])
    let repository = try ConversationRepository(databaseURL: url)
    try await repository.save([conversation])
    let reopened = try ConversationRepository(databaseURL: url)
    let loaded = try await reopened.load()
    expectNoDifference(loaded.first?.messages.last?.remoteImages, gallery)
    expectNoDifference(loaded.first?.messages.last?.imageGalleryLayout, layout)
    let page = try await reopened.messagePage(conversationID: conversation.id, request: MessagePageRequest(limit: 1))
    expectNoDifference(page.items.first?.remoteImages, gallery)
    expectNoDifference(page.items.first?.imageGalleryLayout, layout)
    let next = try await reopened.messagePage(conversationID: conversation.id,
        request: MessagePageRequest(before: try #require(page.nextCursor), limit: 1))
    expectNoDifference(next.items.first?.text, "Compare")
    var database: OpaquePointer?
    try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    try #require(sqlite3_exec(database, "ALTER TABLE messages DROP COLUMN image_gallery_layout_json; ALTER TABLE messages DROP COLUMN remote_images_json; ALTER TABLE messages DROP COLUMN external_channel_source_json; UPDATE schema_version SET version=14", nil, nil, nil) == SQLITE_OK)
    let migrated = try ConversationRepository(databaseURL: url)
    let legacy = try await migrated.load()
    expectNoDifference(legacy.first?.messages.last?.remoteImages, nil)
    try await migrated.save([conversation])
    let restored = try await migrated.load()
    expectNoDifference(restored.first?.messages.last?.remoteImages, gallery)
    expectNoDifference(restored.first?.messages.last?.imageGalleryLayout, layout)
}

@Test func mixedImageGallerySQLiteRoundTripKeepsOrderAndRejectsMismatch() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "mixed-gallery.sqlite3")
    let local = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "local.png",
        mimeType: "image/png", byteCount: 42, kind: .image, altText: "Local")
    let remote = try RemoteAttachmentReference(url: "https://example.com/remote.png", alt: "Remote")
    let layout = try ImageGalleryLayout(items: [.remote(remote), .attachment(local.id)])
    let conversation = Conversation(messages: [.init(role: .assistant, text: "Compare",
        attachments: [local], remoteImages: try RemoteImageGallery(images: [remote]), imageGalleryLayout: layout)])
    let repository = try ConversationRepository(databaseURL: url)
    try await repository.save([conversation])
    let reopened = try ConversationRepository(databaseURL: url)
    let loaded = try await reopened.load()
    let message = try #require(loaded.first?.messages.first)
    expectNoDifference(message.attachments, [local])
    expectNoDifference(message.remoteImages, try RemoteImageGallery(images: [remote]))
    expectNoDifference(message.imageGalleryLayout, layout)
    #expect(layout.matches(attachments: message.attachments, remoteGallery: message.remoteImages))

    var invalid = conversation
    invalid.messages[0].imageGalleryLayout = try ImageGalleryLayout(items: [.attachment(local.id)])
    await #expect(throws: PersistenceError.self) { try await reopened.save([invalid]) }

    let statement = "UPDATE messages SET remote_images_json='null' WHERE id='\(conversation.messages[0].id.uuidString)'"
    var database: OpaquePointer?
    try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    try #require(sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK)
    await #expect(throws: PersistenceError.self) { try await reopened.load() }
}

@Test func remoteAttachmentSQLiteMigrationAndPaging() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "remote.sqlite3")
    let reference = try RemoteAttachmentReference(url: "https://example.com/report?sig=a%2Bb", alt: "報表")
    var conversation = Conversation(messages: [.init(role: .assistant, text: "", remoteAttachment: reference)])
    let repository = try ConversationRepository(databaseURL: url)
    try await repository.save([conversation])
    let reopened = try ConversationRepository(databaseURL: url)
    let loaded = try await reopened.load()
    expectNoDifference(loaded.first?.messages.first?.remoteAttachment, reference)
    let page = try await reopened.messagePage(conversationID: conversation.id)
    expectNoDifference(page.items.first?.remoteAttachment, reference)
    var database: OpaquePointer?
    #expect(sqlite3_open(url.path, &database) == SQLITE_OK)
    defer { sqlite3_close(database) }
    #expect(sqlite3_exec(database, "ALTER TABLE messages DROP COLUMN image_gallery_layout_json; ALTER TABLE messages DROP COLUMN remote_images_json; ALTER TABLE messages DROP COLUMN remote_attachment_json; ALTER TABLE messages DROP COLUMN external_channel_source_json; UPDATE schema_version SET version=13", nil, nil, nil) == SQLITE_OK)
    let migrated = try ConversationRepository(databaseURL: url)
    let legacy = try await migrated.load()
    expectNoDifference(legacy.first?.messages.first?.remoteAttachment, nil)
    conversation.messages[0].remoteAttachment = reference
    try await migrated.save([conversation])
    let restored = try await migrated.load()
    expectNoDifference(restored.first?.messages.first?.remoteAttachment, reference)
    #expect(sqlite3_exec(database, "UPDATE messages SET remote_attachment_json='{\"url\":\"file:///private/report\"}'", nil, nil, nil) == SQLITE_OK)
    await #expect(throws: PersistenceError.self) { try await migrated.load() }
}

private func persistenceTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeVersion18ConversationTable(at url: URL) throws {
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close(raw) }
    let sql = """
    PRAGMA foreign_keys=OFF;
    BEGIN IMMEDIATE;
    DROP TABLE deleted_conversations;
    CREATE TABLE conversations_v18(id TEXT PRIMARY KEY NOT NULL,title TEXT NOT NULL,provider_id TEXT NOT NULL,model_id TEXT NOT NULL,updated_at REAL NOT NULL,hidden_at REAL NOT NULL DEFAULT 0,next_message_ordinal INTEGER NOT NULL DEFAULT 0,reasoning_effort TEXT NOT NULL DEFAULT 'disabled' CHECK(reasoning_effort IN ('disabled','minimal','low','medium','high','xhigh')),message_addresses_json TEXT NOT NULL DEFAULT '{}',agent_binding_json TEXT NOT NULL DEFAULT 'null') STRICT;
    INSERT INTO conversations_v18 SELECT id,title,provider_id,model_id,updated_at,hidden_at,next_message_ordinal,reasoning_effort,message_addresses_json,agent_binding_json FROM conversations;
    DROP TABLE conversations;
    ALTER TABLE conversations_v18 RENAME TO conversations;
    CREATE INDEX idx_conversations_updated_at ON conversations(updated_at DESC);
    CREATE INDEX idx_conversations_hidden_at ON conversations(hidden_at,updated_at DESC);
    CREATE INDEX idx_conversations_page ON conversations(updated_at DESC,id DESC);
    UPDATE schema_version SET version=18 WHERE singleton=1;
    COMMIT;
    """
    try #require(sqlite3_exec(raw, sql, nil, nil, nil) == SQLITE_OK)
}

@Test(arguments: [ReasoningEffort.high, .max])
func sqliteRoundTripAndSchemaMigrationAreIdempotent(effort: ReasoningEffort) async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "chat.sqlite3")
    let attachment = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "design.pdf", mimeType: "application/pdf", byteCount: 42, kind: .document)
    let conversation = Conversation(title: "Architecture", providerID: "openai", modelID: "gpt-test", reasoningEffort: effort, messages: [.init(role: .user, text: "hello", attachments: [attachment]), .init(role: .assistant, text: "world")])
    let first = try ConversationRepository(databaseURL: url)
    try await first.save([conversation])
    #expect(try await first.schemaVersion() == ConversationRepository.currentSchemaVersion)
    let second = try ConversationRepository(databaseURL: url)
    #expect(try await second.schemaVersion() == ConversationRepository.currentSchemaVersion)
    let loaded = try await second.load()
    #expect(loaded.count == 1)
    #expect(loaded[0].id == conversation.id)
    #expect(loaded[0].messages.map(\.text) == ["hello", "world"])
    #expect(loaded[0].messages[0].attachments == [attachment])
    #expect(loaded[0].reasoningEffort == effort)
}

@Test func migratingVersion18ToMaximumReasoningPreservesMessagesSearchAndUnreadState() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "migration-18.sqlite3")
    let conversation = Conversation(title: "Migration fixture", messages: [.init(role: .user, text: "searchable migration message")])
    let original = try ConversationRepository(databaseURL: url)
    try await original.save([conversation])
    let state = try await original.updateReadState(conversationID: conversation.id, action: .unread,
        at: Date(timeIntervalSince1970: 1_700_000_000), expectedBinding: nil)
    let before = try await original.load()
    #expect(try await original.search("searchable").count == 1)
    try makeVersion18ConversationTable(at: url)
    let migrated = try ConversationRepository(databaseURL: url)
    #expect(try await migrated.schemaVersion() == ConversationRepository.currentSchemaVersion)
    #expect(try await migrated.load() == before)
    #expect(try await migrated.unreadState(conversationID: conversation.id) == state)
    #expect(try await migrated.search("searchable").count == 1)
    var updated = try #require(try await migrated.load().first)
    updated.reasoningEffort = .max
    try await migrated.save([updated])
    let reopened = try ConversationRepository(databaseURL: url)
    #expect(try await reopened.load().first?.reasoningEffort == .max)
    #expect(try await reopened.unreadState(conversationID: conversation.id) == state)
    #expect(try await reopened.search("searchable").count == 1)
}

@Test func competingVersion18MigrationsRetainTheSameConversation() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "concurrent-migration.sqlite3")
    let original = try ConversationRepository(databaseURL: url)
    let chat = Conversation(title: "Concurrent migration", messages: [.init(role: .user, text: "Keep this message")])
    try await original.save([chat])
    let expected = try await original.load()
    try makeVersion18ConversationTable(at: url)
    async let a = Task.detached { try ConversationRepository(databaseURL: url) }.value
    async let b = Task.detached { try ConversationRepository(databaseURL: url) }.value
    let (first, second) = try await (a, b)
    #expect(try await first.schemaVersion() == ConversationRepository.currentSchemaVersion)
    #expect(try await second.schemaVersion() == ConversationRepository.currentSchemaVersion)
    #expect(try await first.load() == expected)
    #expect(try await second.load() == expected)
}

@Test func failedMaximumReasoningMigrationRollsBackWithoutDeletingData() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "failed-migration.sqlite3")
    let original = try ConversationRepository(databaseURL: url)
    let chat = Conversation(title: "Must survive", messages: [.init(role: .user, text: "Keep this message")])
    try await original.save([chat])
    let expected = try await original.load()
    try makeVersion18ConversationTable(at: url)
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close(raw) }
    let orphanID = UUID().uuidString, missingID = UUID().uuidString
    let orphan = "INSERT INTO messages(id,conversation_id,ordinal,role,text,created_at) VALUES('\(orphanID)','\(missingID)',0,'user','orphan',1)"
    try #require(sqlite3_exec(raw, orphan, nil, nil, nil) == SQLITE_OK)
    #expect(throws: PersistenceError.self) { _ = try ConversationRepository(databaseURL: url) }
    var statement: OpaquePointer?
    try #require(sqlite3_prepare_v2(raw, "SELECT version FROM schema_version WHERE singleton=1", -1, &statement, nil) == SQLITE_OK)
    try #require(sqlite3_step(statement) == SQLITE_ROW)
    #expect(sqlite3_column_int(statement, 0) == 18)
    sqlite3_finalize(statement)
    try #require(sqlite3_exec(raw, "DELETE FROM messages WHERE id='\(orphanID)'", nil, nil, nil) == SQLITE_OK)
    let repaired = try ConversationRepository(databaseURL: url)
    #expect(try await repaired.schemaVersion() == ConversationRepository.currentSchemaVersion)
    #expect(try await repaired.load() == expected)
}

@Test func hiddenChatsRoundTripAndVersionThreeMigratesWithoutHidingExistingChats() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let roundTripURL = directory.appending(path: "hidden-round-trip.sqlite3")
    let hiddenAt = Date(timeIntervalSince1970: 1_725_000_000)
    let visible = Conversation(title: "Visible")
    let hidden = Conversation(title: "Hidden", hiddenAt: hiddenAt)
    let repository = try ConversationRepository(databaseURL: roundTripURL)
    try await repository.save([visible, hidden])
    let loaded = try await repository.load()
    #expect(loaded.first(where: { $0.id == visible.id })?.hiddenAt == nil)
    #expect(loaded.first(where: { $0.id == hidden.id })?.hiddenAt == hiddenAt)

    let legacyURL = directory.appending(path: "version-three.sqlite3")
    var database: OpaquePointer?
    #expect(sqlite3_open(legacyURL.path, &database) == SQLITE_OK)
    defer { if let database { sqlite3_close_v2(database) } }
    let versionThreeSchema = """
    PRAGMA foreign_keys = ON;
    CREATE TABLE schema_version(singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL);
    INSERT INTO schema_version(singleton,version) VALUES(1,3);
    CREATE TABLE conversations(id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, provider_id TEXT NOT NULL, model_id TEXT NOT NULL, updated_at REAL NOT NULL) STRICT;
    CREATE TABLE messages(id TEXT PRIMARY KEY NOT NULL, conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE, ordinal INTEGER NOT NULL, role TEXT NOT NULL CHECK(role IN ('system','user','assistant','tool')), text TEXT NOT NULL, created_at REAL NOT NULL, attachments_json TEXT NOT NULL DEFAULT '[]', delivery_status TEXT NOT NULL DEFAULT 'succeeded' CHECK(delivery_status IN ('queued','streaming','succeeded','failed','cancelled')), delivery_error TEXT, reasoning_text TEXT NOT NULL DEFAULT '', tool_activities_json TEXT NOT NULL DEFAULT '[]', reply_to_message_id TEXT, reactions_json TEXT NOT NULL DEFAULT '[]', UNIQUE(conversation_id,ordinal)) STRICT;
    CREATE VIRTUAL TABLE conversation_search USING fts5(conversation_id UNINDEXED, content, tokenize='unicode61');
    INSERT INTO conversations(id,title,provider_id,model_id,updated_at) VALUES('00000000-0000-0000-0000-000000000001','Legacy visible','fake','fake-stream',1000);
    INSERT INTO messages(id,conversation_id,ordinal,role,text,created_at,attachments_json,delivery_status,delivery_error,reasoning_text,tool_activities_json,reply_to_message_id,reactions_json) VALUES('00000000-0000-0000-0000-000000000002','00000000-0000-0000-0000-000000000001',7,'user','Legacy message',1000,'[]','succeeded',NULL,'','[]',NULL,'[]');
    INSERT INTO conversation_search(conversation_id,content) VALUES('00000000-0000-0000-0000-000000000001','Legacy visible');
    """
    var errorMessage: UnsafeMutablePointer<CChar>?
    let schemaResult = sqlite3_exec(database, versionThreeSchema, nil, nil, &errorMessage)
    let schemaError = errorMessage.map { String(cString: $0) }
    sqlite3_free(errorMessage)
    #expect(schemaResult == SQLITE_OK, Comment(rawValue: schemaError ?? "Failed to create version 3 fixture"))
    if let database { sqlite3_close_v2(database) }
    database = nil

    let migrated = try ConversationRepository(databaseURL: legacyURL)
    #expect(try await migrated.schemaVersion() == ConversationRepository.currentSchemaVersion)
    let migratedValues = try await migrated.load()
    #expect(migratedValues.count == 1)
    #expect(migratedValues[0].title == "Legacy visible")
    #expect(migratedValues[0].hiddenAt == nil)
    #expect(migratedValues[0].messages.map(\.text) == ["Legacy message"])

    var migratedValue = migratedValues[0]
    migratedValue.messages.append(.init(role: .assistant, text: "After migration"))
    try await migrated.save([migratedValue])
    let newest = try await migrated.messagePage(conversationID: migratedValue.id, request: .init(limit: 1))
    #expect(newest.items.map(\.text) == ["After migration"])
    #expect(newest.nextCursor?.ordinal == 8)
}

@Test func fullTextSearchFindsTitlesAndMessages() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    let alpha = Conversation(title: "Swift architecture", messages: [.init(role: .user, text: "actor isolation")])
    let beta = Conversation(title: "Dinner", messages: [.init(role: .user, text: "noodles")])
    try await repository.save([alpha, beta])
    #expect(try await repository.search("architect").map(\.id) == [alpha.id])
    #expect(try await repository.search("isolation").map(\.id) == [alpha.id])
    #expect(try await repository.search("missing").isEmpty)
}

@Test func repositoryCRUDMaintainsMessageOwnership() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    var value = Conversation(title: "Draft", messages: [.init(role: .user, text: "first")])
    try await repository.upsert(value)
    #expect(try await repository.conversation(id: value.id)?.messages.count == 1)
    value.title = "Updated"; value.messages.append(.init(role: .assistant, text: "second"))
    try await repository.upsert(value)
    #expect(try await repository.conversation(id: value.id)?.title == "Updated")
    #expect(try await repository.conversation(id: value.id)?.messages.map(\.text) == ["first", "second"])
    try await repository.delete(id: value.id)
    #expect(try await repository.conversation(id: value.id) == nil)
}

@Test func failedSaveRollsBackWholeSnapshot() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    let original = Conversation(title: "Original", messages: [.init(role: .user, text: "safe")])
    try await repository.save([original])
    let duplicateID = UUID()
    let invalid = Conversation(title: "Invalid", messages: [.init(id: duplicateID, role: .user, text: "one"), .init(id: duplicateID, role: .assistant, text: "two")])
    await #expect(throws: (any Error).self) { try await repository.save([invalid]) }
    let loaded = try await repository.load()
    #expect(loaded.map(\.id) == [original.id])
    #expect(loaded[0].messages.first?.text == "safe")
}

@Test func legacyJSONImportsOnceAndKeepsBackupAndMarker() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = directory.appending(path: "conversations.json")
    let expected = Conversation(title: "Legacy", messages: [.init(role: .user, text: "import me")])
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .secondsSince1970
    try encoder.encode([expected]).write(to: legacy, options: .atomic)
    let store = ConversationStore(fileURL: legacy)
    #expect(try await store.load().map(\.id) == [expected.id])
    #expect(FileManager.default.fileExists(atPath: legacy.path))
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: "conversations.json.migrated-backup").path))
    #expect(FileManager.default.fileExists(atPath: directory.appending(path: ".sqlite-migration-complete").path))
    #expect(try await store.load().count == 1)
}

@Test func invalidLegacyIsPreservedAndDoesNotCreateMarker() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let legacy = directory.appending(path: "conversations.json")
    let bytes = Data("not-json".utf8); try bytes.write(to: legacy)
    let store = ConversationStore(fileURL: legacy)
    await #expect(throws: PersistenceError.self) { _ = try await store.load() }
    #expect(try Data(contentsOf: legacy) == bytes)
    #expect(!FileManager.default.fileExists(atPath: directory.appending(path: ".sqlite-migration-complete").path))
}

@Test func concurrentActorSavesRemainConsistent() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    await withTaskGroup(of: Void.self) { group in
        for index in 0..<20 {
            group.addTask {
                let value = Conversation(title: "Snapshot \(index)", messages: [.init(role: .user, text: "value \(index)")])
                try? await repository.save([value])
            }
        }
    }
    let loaded = try await repository.load()
    #expect(loaded.count == 1)
    #expect(loaded[0].messages.count == 1)
}

@Test func deletingOneConversationDoesNotRewriteOtherHistories() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "targeted-delete.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let removed = Conversation(title: "Removed quartz", messages: [.init(role: .user, text: "removed zircon")])
    let retained = Conversation(title: "Retained sapphire", messages: [.init(role: .user, text: "retained emerald")])
    try await repository.save([removed, retained])

    // Reject writes to the unrelated conversation. A snapshot rewrite would
    // delete and recreate its messages, even when its contents have not changed.
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    let trigger = "CREATE TRIGGER protect_other_history BEFORE DELETE ON messages WHEN OLD.conversation_id = '\(retained.id.uuidString)' BEGIN SELECT RAISE(ABORT, 'unrelated history changed'); END"
    try #require(sqlite3_exec(raw, trigger, nil, nil, nil) == SQLITE_OK)

    try await repository.delete(id: removed.id)
    #expect(try await repository.conversation(id: removed.id) == nil)
    #expect(try await repository.conversation(id: retained.id)?.messages.map(\.text) == ["retained emerald"])
    #expect(try await repository.search("quartz").isEmpty)
    #expect(try await repository.search("sapphire").map(\.id) == [retained.id])
    #expect(try await repository.searchMessages("zircon").isEmpty)
    #expect(try await repository.searchMessages("emerald").map(\.conversationID) == [retained.id])
}

@Test(.timeLimit(.minutes(1))) func blockedDatabaseCommitFencesDoNotStarveSwiftTasks() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let count = 12
    var repositories: [(ConversationRepository, Conversation)] = []
    for index in 0..<count {
        let repository = try ConversationRepository(databaseURL: directory.appending(path: "database-\(index).sqlite3"))
        let conversation = Conversation(title: "Fixture \(index)")
        try await repository.save([conversation])
        repositories.append((repository, conversation))
    }
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let writes = repositories.map { repository, conversation in
        Task.detached {
            try await repository.upsert(conversation, commit: { operation in
                entered.signal()
                guard release.wait(timeout: .now() + 20) == .success else { throw CancellationError() }
                try operation()
            })
        }
    }
    defer { for _ in writes { release.signal() }; for write in writes { write.cancel() } }
    for _ in writes {
        let reached = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: entered.wait(timeout: .now() + 15) == .success)
            }
        }
        try #require(reached)
    }
    // This task must make progress while every synchronous fence is blocked.
    let witness = Task.detached { 42 }
    #expect(await witness.value == 42)
    for _ in writes { release.signal() }
    for write in writes { try await write.value }
}

@Test func upsertUsesFreshDatabaseStateAtCommit() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "concurrent-upsert.sqlite3")
    let first = try ConversationRepository(databaseURL: url)
    let second = try ConversationRepository(databaseURL: url)
    var target = Conversation(title: "Target", messages: [.init(role: .user, text: "initial")])
    var changed = Conversation(title: "Before", messages: [.init(role: .user, text: "old message")])
    let removed = Conversation(title: "Deleted by peer")
    let added = Conversation(title: "Created by peer")
    try await first.save([target, changed, removed])
    target.messages.append(.init(role: .assistant, text: "new reply"))
    changed.title = "Updated by peer"
    changed.messages.append(.init(role: .user, text: "peer update"))
    let peerValue = changed
    let reachedCommit = DispatchSemaphore(value: 0), peerFinished = DispatchSemaphore(value: 0)
    let peer = Task.detached {
        let reached = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: reachedCommit.wait(timeout: .now() + 10) == .success)
            }
        }
        guard reached else { throw CancellationError() }
        defer { peerFinished.signal() }
        try await second.upsert(peerValue)
        try await second.delete(id: removed.id)
        try await second.upsert(added)
    }
    defer { reachedCommit.signal(); peerFinished.signal(); peer.cancel() }
    try await first.upsert(target, commit: { operation in
        reachedCommit.signal()
        guard peerFinished.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
        try operation()
    })
    try await peer.value
    #expect(try await first.conversation(id: target.id)?.messages.map(\.text) == ["initial", "new reply"])
    #expect(try await first.conversation(id: changed.id)?.title == "Updated by peer")
    #expect(try await first.conversation(id: changed.id)?.messages.map(\.text) == ["old message", "peer update"])
    #expect(try await first.conversation(id: removed.id) == nil)
    #expect(try await first.conversation(id: added.id)?.title == "Created by peer")
}

@Test func staleWritesCannotRecreateAnExplicitlyDeletedConversation() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "deleted-conversation-fence.sqlite3")
    let first = try ConversationRepository(databaseURL: url)
    let second = try ConversationRepository(databaseURL: url)
    let deleted = Conversation(title: "Deleted", messages: [.init(role: .user, text: "private history")])
    let other = Conversation(title: "Other")
    try await first.save([deleted, other])
    try await second.delete(id: deleted.id)
    await #expect(throws: (any Error).self) { try await first.upsert(deleted) }
    await #expect(throws: (any Error).self) { try await first.save([deleted, other]) }
    let reopened = try ConversationRepository(databaseURL: url)
    await #expect(throws: (any Error).self) { try await reopened.upsert(deleted) }
    #expect(try await reopened.conversation(id: deleted.id) == nil)
    #expect(try await reopened.conversation(id: other.id) != nil)
    #expect(try await reopened.search("private").isEmpty)
    let fresh = Conversation(title: "New chat")
    try await reopened.upsert(fresh)
    #expect(try await reopened.conversation(id: fresh.id) != nil)
    // A conversation can be deleted before its first asynchronous save lands.
    let notYetSaved = Conversation(title: "Deleted before first save")
    try await second.delete(id: notYetSaved.id)
    await #expect(throws: PersistenceError.conversationDeleted(notYetSaved.id)) { try await first.upsert(notYetSaved) }
}

@Test func incomingOwnerCreationIgnoresUnrelatedRecreatedConversation() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "incoming-owner.sqlite3"))
    let other = Conversation(title: "Other", messages: [.init(role: .user, text: "keep")])
    try await repository.save([other])
    try await repository.delete(id: other.id)
    let token = try await repository.recreateDeletedConversation(other)
    var candidate = Conversation(title: "New incoming owner")
    candidate.agentBinding = .init(accountID: "owner", agentID: UUID())
    let resolved = try await repository.resolveInboundOwner(candidate, commit: { try $0() })
    #expect(resolved.id == candidate.id)
    let saved = try #require(try await repository.conversationWithIncarnation(id: other.id))
    #expect(saved.recreationToken == token)
    #expect(saved.conversation.messages.map(\.text) == ["keep"])
}

@Test func incomingOwnerCreationRechecksUniquenessAtCommit() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "incoming-owner-race.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    var existing = Conversation(title: "Existing")
    existing.agentBinding = .init(accountID: "other", agentID: UUID())
    try await repository.save([existing])
    let binding = DirectConversationAgentBinding(accountID: "candidate", agentID: UUID())
    var candidate = Conversation(title: "Candidate"); candidate.agentBinding = binding
    let bindingJSON = String(decoding: try JSONEncoder().encode(binding), as: UTF8.self)
    let path = url.path, existingID = existing.id
    let result = try await repository.resolveInboundOwner(candidate, commit: { operation in
        var raw: OpaquePointer?
        guard sqlite3_open(path, &raw) == SQLITE_OK else { throw CancellationError() }
        defer { sqlite3_close_v2(raw) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(raw, "UPDATE conversations SET agent_binding_json=? WHERE id=?", -1, &statement, nil) == SQLITE_OK else { throw CancellationError() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, bindingJSON, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_bind_text(statement, 2, existingID.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_DONE else { throw CancellationError() }
        try operation()
    })
    #expect(result.id == existing.id)
    #expect(try await repository.conversation(id: candidate.id) == nil)
    #expect(try await repository.uniqueBoundConversation(accountID: binding.accountID, agentID: binding.agentID)?.id == existing.id)
}

@Test func deletedConversationFenceSurvivesDatabaseSalvage() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "deleted-salvage.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let deleted = Conversation(title: "Deleted")
    let retained = Conversation(title: "Retained", messages: [.init(role: .user, text: "recover me")])
    try await repository.save([deleted, retained])
    try await repository.delete(id: deleted.id)
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    let damage = "PRAGMA ignore_check_constraints=ON; UPDATE conversation_read_state SET unread_count=-1 WHERE conversation_id='\(retained.id.uuidString)'; PRAGMA ignore_check_constraints=OFF"
    try #require(sqlite3_exec(raw, damage, nil, nil, nil) == SQLITE_OK)
    let recovered = try ConversationRepository(databaseURL: url)
    #expect(recovered.initialRecoveryReport?.kind == .salvaged)
    #expect(try await recovered.conversation(id: retained.id)?.messages.first?.text == "recover me")
    await #expect(throws: PersistenceError.conversationDeleted(deleted.id)) { try await recovered.upsert(deleted) }
    #expect(try await recovered.conversation(id: deleted.id) == nil)
}

@Test func explicitRecreationFencesOldSnapshotsAndOldIncarnations() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "explicit-recreation.sqlite3")
    let first = try ConversationRepository(databaseURL: url)
    let peer = try ConversationRepository(databaseURL: url)
    let original = Conversation(title: "Original", messages: [.init(role: .user, text: "old")])
    try await first.upsert(original)
    try await peer.delete(id: original.id)
    let fresh = Conversation(id: original.id, title: "Fresh", messages: [.init(role: .user, text: "fresh")])
    let token = try await peer.recreateDeletedConversation(fresh)
    await #expect(throws: PersistenceError.conversationDeleted(original.id)) { try await first.upsert(original) }
    await #expect(throws: PersistenceError.conversationDeleted(original.id)) { try await first.delete(id: original.id) }
    #expect(try await peer.conversation(id: original.id)?.title == "Fresh")
    let reopened = try ConversationRepository(databaseURL: url)
    let snapshot = try #require(try await reopened.conversationWithIncarnation(id: original.id))
    #expect(snapshot.recreationToken == token)
    var updated = snapshot.conversation; updated.title = "Updated"
    try await reopened.upsert(updated, recreationToken: token)
    try await peer.delete(id: original.id, recreationToken: token)
    let next = try await peer.recreateDeletedConversation(fresh)
    #expect(next != token)
    await #expect(throws: PersistenceError.conversationDeleted(original.id)) { try await reopened.upsert(updated, recreationToken: token) }
    await #expect(throws: PersistenceError.conversationDeleted(original.id)) { try await reopened.delete(id: original.id, recreationToken: token) }
    #expect(try await peer.conversation(id: original.id)?.title == "Fresh")
    try await peer.delete(id: original.id, recreationToken: next)
    #expect(try await peer.conversation(id: original.id) == nil)
}

@Test func recoveredRecreationRetainsItsIncarnationToken() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "recreated-salvage.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let old = Conversation(title: "Old")
    try await repository.upsert(old)
    try await repository.delete(id: old.id)
    let fresh = Conversation(id: old.id, title: "Fresh", messages: [.init(role: .user, text: "keep fresh")])
    let token = try await repository.recreateDeletedConversation(fresh)
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    let damage = "PRAGMA ignore_check_constraints=ON; UPDATE conversation_read_state SET unread_count=-1 WHERE conversation_id='\(fresh.id.uuidString)'; PRAGMA ignore_check_constraints=OFF"
    try #require(sqlite3_exec(raw, damage, nil, nil, nil) == SQLITE_OK)
    let recovered = try ConversationRepository(databaseURL: url)
    #expect(recovered.initialRecoveryReport?.kind == .salvaged)
    let snapshot = try #require(try await recovered.conversationWithIncarnation(id: fresh.id))
    #expect(snapshot.recreationToken == token)
    #expect(snapshot.conversation.messages.first?.text == "keep fresh")
    await #expect(throws: PersistenceError.conversationDeleted(old.id)) { try await recovered.upsert(old) }
    try await recovered.upsert(snapshot.conversation, recreationToken: token)
}

@Test func invalidDeletedConversationAuthorityDoesNotResetTheDatabase() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "invalid-deletion-authority.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let retained = Conversation(title: "Still here")
    try await repository.save([retained])
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    try #require(sqlite3_exec(raw, "INSERT INTO deleted_conversations(id) VALUES('invalid')", nil, nil, nil) == SQLITE_OK)
    #expect(throws: PersistenceError.self) { _ = try ConversationRepository(databaseURL: url) }
    try #require(sqlite3_exec(raw, "DELETE FROM deleted_conversations WHERE id='invalid'", nil, nil, nil) == SQLITE_OK)
    let repaired = try ConversationRepository(databaseURL: url)
    #expect(try await repaired.conversation(id: retained.id)?.title == "Still here")
}

@Test func competingVersion19DeletionFenceMigrationsPreserveHistory() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "concurrent-deletion-fence-migration.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let retained = Conversation(title: "Keep", messages: [.init(role: .user, text: "still here")])
    try await repository.save([retained])
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    try #require(sqlite3_exec(raw, "BEGIN IMMEDIATE; DROP TABLE deleted_conversations; UPDATE schema_version SET version=19 WHERE singleton=1; COMMIT", nil, nil, nil) == SQLITE_OK)
    async let first = Task.detached { try ConversationRepository(databaseURL: url) }.value
    async let second = Task.detached { try ConversationRepository(databaseURL: url) }.value
    let (a, b) = try await (first, second)
    #expect(try await a.schemaVersion() == ConversationRepository.currentSchemaVersion)
    #expect(try await b.conversation(id: retained.id)?.messages.first?.text == "still here")
    try await a.delete(id: retained.id)
    await #expect(throws: PersistenceError.conversationDeleted(retained.id)) { try await b.upsert(retained) }
}

@Test func upsertDoesNotRewriteOtherHistories() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "targeted-upsert.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    var changed = Conversation(title: "Changed", messages: [.init(role: .user, text: "before")])
    let retained = Conversation(title: "Retained", messages: [.init(role: .user, text: "untouched")])
    try await repository.save([changed, retained])
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    let trigger = "CREATE TRIGGER protect_other_upsert BEFORE DELETE ON messages WHEN OLD.conversation_id = '\(retained.id.uuidString)' BEGIN SELECT RAISE(ABORT, 'unrelated history changed'); END"
    try #require(sqlite3_exec(raw, trigger, nil, nil, nil) == SQLITE_OK)
    changed.messages.append(.init(role: .assistant, text: "after"))
    try await repository.upsert(changed)
    #expect(try await repository.conversation(id: changed.id)?.messages.map(\.text) == ["before", "after"])
    #expect(try await repository.conversation(id: retained.id)?.messages.map(\.text) == ["untouched"])
}

@Test func targetedUpsertDoesNotClaimAnUnreadyIndexIsReady() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "upsert-unready.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let value = Conversation(title: "Original")
    try await repository.save([value])
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    try #require(sqlite3_exec(raw, "UPDATE global_search_state SET ready = 0 WHERE singleton = 1", nil, nil, nil) == SQLITE_OK)
    var changed = value; changed.title = "Changed"
    try await repository.upsert(changed)
    #expect(try await repository.conversation(id: value.id)?.title == "Changed")
    #expect(try await repository.globalSearchReadiness() == .notReady)
}

@Test func leasedUpsertRechecksOwnerAfterCommitFence() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "leased-upsert-race.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let binding = DirectConversationAgentBinding(accountID: "account", agentID: UUID())
    var original = Conversation(title: "Owner", messages: [.init(role: .user, text: "original")])
    original.agentBinding = binding
    try await repository.save([original])
    let lease = try await repository.leaseUniqueBinding(accountID: binding.accountID, agentID: binding.agentID, conversationID: original.id)
    defer { lease.close() }
    var proposed = original; proposed.messages.append(.init(role: .assistant, text: "stale reply"))
    let path = url.path, conversationID = original.id
    await #expect(throws: CancellationError.self) {
        try await repository.upsert(proposed, expectedBinding: binding, bindingLease: lease, commit: { operation in
            var raw: OpaquePointer?
            guard sqlite3_open(path, &raw) == SQLITE_OK else { throw CancellationError() }
            defer { sqlite3_close_v2(raw) }
            let update = "UPDATE conversations SET hidden_at = 100 WHERE id = '\(conversationID.uuidString)'"
            guard sqlite3_exec(raw, update, nil, nil, nil) == SQLITE_OK else { throw CancellationError() }
            try operation()
        })
    }
    let saved = try #require(try await repository.conversation(id: original.id))
    #expect(saved.hiddenAt == Date(timeIntervalSince1970: 100))
    #expect(saved.messages.map(\.text) == ["original"])
}

@Test(arguments: [false, true]) func storeUpsertKeepsMessagesAddedBeforeCommit(historyComplete: Bool) async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
    let older = ChatMessage(role: .user, text: "older history")
    let loaded = ChatMessage(role: .user, text: "loaded message")
    let deleted = ChatMessage(role: .user, text: "explicitly deleted")
    let peerMessage = ChatMessage(role: .assistant, text: "peer message")
    let localMessage = ChatMessage(role: .assistant, text: "local message")
    var initial = Conversation(title: "Paged", messages: [older, loaded, deleted])
    try await store.upsert(initial, replacingLoadedMessageIDs: [], historyComplete: true)
    let peerRepository = try ConversationRepository(databaseURL: directory.appending(path: "conversations.sqlite3"))
    initial.messages = historyComplete ? [older, loaded, localMessage] : [loaded, localMessage]
    let conversationID = initial.id
    let reachedCommit = DispatchSemaphore(value: 0), peerFinished = DispatchSemaphore(value: 0)
    let peer = Task.detached {
        let reached = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: reachedCommit.wait(timeout: .now() + 10) == .success)
            }
        }
        guard reached else { throw CancellationError() }
        defer { peerFinished.signal() }
        var current = try #require(try await peerRepository.conversation(id: conversationID))
        current.messages.append(peerMessage)
        try await peerRepository.upsert(current)
    }
    defer { reachedCommit.signal(); peerFinished.signal(); peer.cancel() }
    let loadedIDs: Set<UUID> = historyComplete ? [older.id, loaded.id, deleted.id] : [loaded.id, deleted.id]
    try await store.upsert(initial, replacingLoadedMessageIDs: loadedIDs, historyComplete: historyComplete, commit: { operation in
        reachedCommit.signal()
        guard peerFinished.wait(timeout: .now() + 10) == .success else { throw CancellationError() }
        try operation()
    })
    try await peer.value
    let saved = try #require(try await store.conversation(id: initial.id))
    #expect(Set(saved.messages.map(\.id)) == Set([older.id, loaded.id, peerMessage.id, localMessage.id]))
    #expect(saved.messages.map(\.id) == [older.id, loaded.id, peerMessage.id, localMessage.id])
}

@Test func conversationDeletionRollsBackWhenIndexCleanupFails() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "delete-rollback.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    let attachment = AttachmentMetadata(id: String(repeating: "b", count: 64), filename: "orchid.png",
        mimeType: "image/png", byteCount: 42, kind: .image)
    let value = Conversation(title: "Violet", messages: [.init(role: .user, text: "lavender", attachments: [attachment])])
    try await repository.save([value])
    var raw: OpaquePointer?
    try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
    defer { sqlite3_close_v2(raw) }
    try #require(sqlite3_exec(raw, "CREATE TRIGGER block_media_delete BEFORE DELETE ON media_search BEGIN SELECT RAISE(ABORT, 'index unavailable'); END", nil, nil, nil) == SQLITE_OK)
    await #expect(throws: PersistenceError.self) { try await repository.delete(id: value.id) }
    #expect(try await repository.conversation(id: value.id)?.messages.first?.text == "lavender")
    #expect(try await repository.search("violet").map(\.id) == [value.id])
    #expect(try await repository.searchMessages("lavender").map(\.conversationID) == [value.id])
    #expect(try await repository.searchMedia("orchid").map(\.conversationID) == [value.id])

    try #require(sqlite3_exec(raw, "DROP TRIGGER block_media_delete", nil, nil, nil) == SQLITE_OK)
    // Failed cleanup rolls back both deletion and the deletion fence.
    try await repository.upsert(value)
    try #require(sqlite3_exec(raw, "UPDATE global_search_state SET ready = 0 WHERE singleton = 1", nil, nil, nil) == SQLITE_OK)
    try await repository.delete(id: value.id)
    #expect(try await repository.conversation(id: value.id) == nil)
    #expect(try await repository.globalSearchReadiness() == .notReady)
    try #require(sqlite3_exec(raw, "UPDATE global_search_state SET ready = 1 WHERE singleton = 1", nil, nil, nil) == SQLITE_OK)
    #expect(try await repository.search("violet").isEmpty)
    #expect(try await repository.searchMessages("lavender").isEmpty)
    #expect(try await repository.searchMedia("orchid").isEmpty)
}

@Test func notADatabaseIsQuarantinedWithoutLosingOriginalBytes() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "chat.sqlite3")
    let original = Data("this is not sqlite".utf8); try original.write(to: url)
    let repository = try ConversationRepository(databaseURL: url)
    #expect(try await repository.load().isEmpty)
    let report = try #require(repository.initialRecoveryReport)
    #expect(report.kind == .freshDatabase)
    let quarantine = try #require(report.quarantineDirectory).appending("/chat.sqlite3")
    #expect(try Data(contentsOf: URL(fileURLWithPath: quarantine)) == original)
}

@Test func lockedDatabaseReturnsTypedBusyError() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "chat.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    var lock: OpaquePointer?
    #expect(sqlite3_open(url.path, &lock) == SQLITE_OK)
    defer { if let lock { sqlite3_exec(lock, "ROLLBACK", nil, nil, nil); sqlite3_close_v2(lock) } }
    #expect(sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    do {
        try await repository.save([Conversation(title: "blocked")])
        Issue.record("Expected busy database error")
    } catch PersistenceError.busy {
        // Expected: the repository neither deletes nor recreates a locked database.
    }
}

@Test func conversationKeysetPaginationIsStableAcrossTiesMutationAndRestart() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "chat.sqlite3")
    let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
    func value(_ suffix: String) -> Conversation {
        Conversation(
            id: UUID(uuidString: "00000000-0000-0000-0000-0000000000\(suffix)")!,
            title: suffix,
            messages: [.init(role: .user, text: suffix)],
            updatedAt: timestamp
        )
    }
    let a = value("01"), b = value("02"), c = value("03"), d = value("04"), e = value("05")
    let repository = try ConversationRepository(databaseURL: url)
    try await repository.save([a, b, c, d, e])

    let fence = PaginationFence(rawValue: UUID(uuidString: "10000000-0000-0000-0000-000000000000")!)
    let first = try await repository.conversationPage(.init(fence: fence, limit: 2))
    #expect(first.fence == fence)
    #expect(first.items.map(\.id) == [e.id, d.id])
    #expect(first.items.allSatisfy { $0.messages.isEmpty })
    #expect(first.hasMore)
    let encodedCursor = try JSONEncoder().encode(first.nextCursor)
    let restartedCursor = try JSONDecoder().decode(ConversationCursor?.self, from: encodedCursor)

    let newer = Conversation(id: UUID(uuidString: "FFFFFFFF-0000-0000-0000-000000000001")!, title: "new", updatedAt: timestamp.addingTimeInterval(10))
    // Remove an already-consumed row and insert ahead of the cursor. Neither
    // mutation can duplicate or skip a remaining row in this request chain.
    try await repository.save([a, b, c, e, newer])
    let restarted = try ConversationRepository(databaseURL: url)
    let second = try await restarted.conversationPage(.init(fence: fence, after: restartedCursor, limit: 2))
    #expect(second.items.map(\.id) == [c.id, b.id])
    #expect(second.hasMore)
    let third = try await restarted.conversationPage(.init(fence: fence, after: second.nextCursor, limit: 2))
    #expect(third.items.map(\.id) == [a.id])
    #expect(!third.hasMore)
    #expect(third.nextCursor == nil)
    #expect((first.items + second.items + third.items).map(\.id) == [e.id, d.id, c.id, b.id, a.id])
}

@Test func messageKeysetPaginationPreservesChronologyAndStableOrdinals() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "chat.sqlite3")
    let repository = try ConversationRepository(databaseURL: url)
    func message(_ index: Int) -> ChatMessage {
        ChatMessage(
            id: UUID(uuidString: "10000000-0000-0000-0000-0000000000\(String(format: "%02d", index))")!,
            role: index.isMultiple(of: 2) ? .user : .assistant,
            text: "m\(index)"
        )
    }
    var conversation = Conversation(
        title: "Long history",
        messages: (0..<7).map(message)
    )
    try await repository.save([conversation])

    let fence = PaginationFence()
    let first = try await repository.messagePage(conversationID: conversation.id, request: .init(fence: fence, limit: 3))
    #expect(first.items.map(\.text) == ["m4", "m5", "m6"])
    #expect(first.hasMore)
    #expect(first.fence == fence)

    // Delete the entire consumed tail, including the cursor boundary. The
    // appended row has an ID below the old boundary ID, so reusing ordinal 4
    // would incorrectly leak it into the next historical page. The persisted
    // ordinal high-water mark must instead keep it newer than the cursor.
    conversation.messages.removeAll { ["m4", "m5", "m6"].contains($0.text) }
    conversation.messages.append(.init(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        role: .user,
        text: "m7"
    ))
    try await repository.save([conversation])
    let cursorData = try JSONEncoder().encode(first.nextCursor)
    let cursorAfterRestart = try JSONDecoder().decode(MessageCursor?.self, from: cursorData)
    let restarted = try ConversationRepository(databaseURL: url)
    let second = try await restarted.messagePage(conversationID: conversation.id, request: .init(fence: fence, before: cursorAfterRestart, limit: 3))
    #expect(second.items.map(\.text) == ["m1", "m2", "m3"])
    #expect(second.hasMore)
    let third = try await restarted.messagePage(conversationID: conversation.id, request: .init(fence: fence, before: second.nextCursor, limit: 3))
    #expect(third.items.map(\.text) == ["m0"])
    #expect(!third.hasMore)
    #expect((third.items + second.items + first.items).map(\.text) == (0..<7).map { "m\($0)" })

    let refreshed = try await restarted.messagePage(conversationID: conversation.id, request: .init(limit: 2))
    #expect(refreshed.items.map(\.text) == ["m3", "m7"])
}

@Test func paginationClampsLimitsAndEmptyConversationReturnsTerminalPage() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    let conversation = Conversation(title: "Empty")
    try await repository.save([conversation])
    let conversationPage = try await repository.conversationPage(.init(limit: 0))
    #expect(conversationPage.items.count == 1)
    let messagePage = try await repository.messagePage(conversationID: conversation.id, request: .init(limit: -20))
    #expect(messagePage.items.isEmpty)
    #expect(!messagePage.hasMore)
    #expect(messagePage.nextCursor == nil)
}

@Test func paginationClampsOversizedLimitsToFiveHundred() async throws {
    let directory = try persistenceTemporaryDirectory(); defer { try? FileManager.default.removeItem(at: directory) }
    let repository = try ConversationRepository(databaseURL: directory.appending(path: "chat.sqlite3"))
    let messages = (0..<501).map { ChatMessage(role: .user, text: "m\($0)") }
    let primary = Conversation(title: "Large", messages: messages)
    let others = (0..<500).map { Conversation(title: "c\($0)") }
    try await repository.save([primary] + others)

    let conversations = try await repository.conversationPage(.init(limit: .max))
    #expect(conversations.items.count == 500)
    #expect(conversations.hasMore)
    #expect(conversations.nextCursor != nil)

    let messagePage = try await repository.messagePage(conversationID: primary.id, request: .init(limit: .max))
    #expect(messagePage.items.count == 500)
    #expect(messagePage.hasMore)
    #expect(messagePage.nextCursor != nil)
}
