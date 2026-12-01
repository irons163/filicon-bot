import CryptoKit
import CSQLite
import Darwin
import FiliconDomain
import Foundation

public enum PersistenceRecoveryKind: String, Codable, Hashable, Sendable {
    case healthy, searchIndexRebuilt, salvaged, freshDatabase, recoveryRequired
}

public struct PersistenceRejectedRow: Codable, Hashable, Sendable {
    public let table: String
    public let rowIdentifier: String
    public let reason: String
}

public struct PersistenceQuarantineArtifact: Codable, Hashable, Sendable {
    public let filename: String
    public let byteCount: Int
    public let sha256: String
}

public struct PersistenceRecoveryReport: Codable, Hashable, Sendable {
    public let generation: UUID
    public let kind: PersistenceRecoveryKind
    public let createdAt: Date
    public let quarantineDirectory: String?
    public let artifacts: [PersistenceQuarantineArtifact]
    public let recoveredConversations: Int
    public let recoveredMessages: Int
    public let rejectedRows: [PersistenceRejectedRow]
    public let summary: String
}

enum ConversationRecovery {
    private struct Marker: Codable {
        let generation: UUID
        let quarantineDirectory: String
        let databaseFilename: String
        let stagingPath: String
        var phase: String
    }

    private struct SalvageConversation {
        var value: Conversation
        var messages: [(ordinal: Int, value: ChatMessage)]
        var unreadState: ConversationUnreadState?
        var activityReceipts: [(id: UUID, at: Date)] = []
    }

    private struct OwnerEpoch: Sendable {
        let accountID: String
        let agentID: UUID
        let value: Int
    }

    private final class RecoveryLock {
        private let descriptor: Int32
        init(url: URL, shared: Bool = false) throws {
            try rejectSymlink(url)
            descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw PersistenceError.unsafePath(url.path) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                  fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
                Darwin.close(descriptor); throw PersistenceError.unsafePath(url.path)
            }
            var acquired = false
            for _ in 0..<40 {
                if flock(descriptor, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 { acquired = true; break }
                if errno != EWOULDBLOCK { break }
                usleep(50_000)
            }
            guard acquired else { Darwin.close(descriptor); throw PersistenceError.busy(operation: "coordinate recovery") }
        }
        deinit { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
    }

    static func withSharedRecoveryLock<Value>(databaseURL: URL, _ body: () throws -> Value) throws -> Value {
        let lockURL = databaseURL.deletingLastPathComponent().appending(path: ".\(databaseURL.lastPathComponent).recovery.lock")
        let lock = try RecoveryLock(url: lockURL, shared: true)
        return try withExtendedLifetime(lock) { try body() }
    }

    /// Keep recovery inspection and the caller's database initialization in
    /// one exclusive lock. Otherwise another opener can inspect an empty or
    /// partially migrated database and mistake it for damaged user data.
    static func withPreparedDatabase<Value>(databaseURL rawURL: URL,
                                            _ initialize: (PersistenceRecoveryReport?) throws -> Value) throws -> Value {
        let databaseURL = try validatedDatabaseURL(rawURL)
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appending(path: ".\(databaseURL.lastPathComponent).recovery.lock")
        let markerURL = directory.appending(path: ".\(databaseURL.lastPathComponent).recovery.json")
        let lock = try RecoveryLock(url: lockURL)
        return try withExtendedLifetime(lock) {
            let report = try prepareLocked(databaseURL: databaseURL, markerURL: markerURL)
            return try initialize(report)
        }
    }

    private static func prepareLocked(databaseURL: URL, markerURL: URL) throws -> PersistenceRecoveryReport? {
        try resumeInterruptedIfNeeded(databaseURL: databaseURL, markerURL: markerURL)
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return nil }
        try rejectSymlink(databaseURL)
        let rawSnapshot = try snapshotCompanions(databaseURL)
        defer { try? FileManager.default.removeItem(at: rawSnapshot) }

        let header = (try? Data(contentsOf: databaseURL, options: .mappedIfSafe).prefix(16)) ?? Data()
        let sqliteHeader = Data("SQLite format 3\0".utf8)
        if header != sqliteHeader {
            try ensureDatabaseSnapshot(databaseURL, in: rawSnapshot)
            return try quarantineAndSalvage(databaseURL: databaseURL, markerURL: markerURL, rawSnapshot: rawSnapshot, sourceSchemaTrusted: false)
        }

        let inspection: Inspection
        do { inspection = try inspect(databaseURL) }
        catch let error as PersistenceError {
            switch error {
            case .recoveryRequired: throw error
            default:
                try ensureDatabaseSnapshot(databaseURL, in: rawSnapshot)
                return try quarantineAndSalvage(databaseURL: databaseURL, markerURL: markerURL, rawSnapshot: rawSnapshot, sourceSchemaTrusted: false)
            }
        }
        if inspection.authorityHealthy {
            if inspection.integrityHealthy && inspection.searchHealthy { return nil }
            try ensureDatabaseSnapshot(databaseURL, in: rawSnapshot)
            do {
                let database = try SQLiteDatabase(url: databaseURL)
                try database.configure()
                try rebuildIndexes(database)
                guard try check(database, pragma: "integrity_check") else { throw PersistenceError.corrupt(operation: "verify rebuilt indexes") }
                return PersistenceRecoveryReport(
                    generation: UUID(), kind: .searchIndexRebuilt, createdAt: Date(), quarantineDirectory: nil,
                    artifacts: [], recoveredConversations: inspection.conversationCount,
                    recoveredMessages: inspection.messageCount, rejectedRows: [],
                    summary: "The conversation search index was rebuilt; conversation data was unchanged."
                )
            } catch {
                return try quarantineAndSalvage(databaseURL: databaseURL, markerURL: markerURL, rawSnapshot: rawSnapshot, sourceSchemaTrusted: true)
            }
        }
        try ensureDatabaseSnapshot(databaseURL, in: rawSnapshot)
        return try quarantineAndSalvage(databaseURL: databaseURL, markerURL: markerURL, rawSnapshot: rawSnapshot, sourceSchemaTrusted: true)
    }

    static func rebuildIndexes(_ database: SQLiteDatabase) throws {
        try database.transaction("rebuild conversation indexes") {
            try database.execute("DROP TABLE IF EXISTS conversation_search", operation: "drop search index")
            try database.execute("DROP TABLE IF EXISTS message_search", operation: "drop message search index")
            try database.execute("DROP TABLE IF EXISTS media_search", operation: "drop media search index")
            try database.execute("DROP TABLE IF EXISTS media_search_fts", operation: "drop media full-text search index")
            try database.execute("DROP TABLE IF EXISTS global_search_state", operation: "drop global search state")
            try database.execute("DROP INDEX IF EXISTS idx_conversations_updated_at", operation: "drop conversation index")
            try database.execute("DROP INDEX IF EXISTS idx_conversations_hidden_at", operation: "drop hidden index")
            try database.execute("DROP INDEX IF EXISTS idx_conversations_page", operation: "drop conversation page index")
            try database.execute("DROP INDEX IF EXISTS idx_messages_conversation_ordinal", operation: "drop message index")
            try database.execute("DROP INDEX IF EXISTS idx_messages_page", operation: "drop message page index")
            try database.execute("CREATE INDEX idx_conversations_updated_at ON conversations(updated_at DESC)", operation: "recreate conversation index")
            try database.execute("CREATE INDEX idx_conversations_hidden_at ON conversations(hidden_at, updated_at DESC)", operation: "recreate hidden index")
            try database.execute("CREATE INDEX idx_conversations_page ON conversations(updated_at DESC, id DESC)", operation: "recreate conversation page index")
            try database.execute("CREATE INDEX idx_messages_conversation_ordinal ON messages(conversation_id,ordinal)", operation: "recreate message index")
            try database.execute("CREATE INDEX idx_messages_page ON messages(conversation_id, ordinal DESC, id DESC)", operation: "recreate message page index")
            try database.execute("CREATE VIRTUAL TABLE conversation_search USING fts5(conversation_id UNINDEXED, content, tokenize='unicode61')", operation: "recreate search index")
            try database.execute("INSERT INTO conversation_search(conversation_id,content) SELECT c.id, c.title || CASE WHEN EXISTS(SELECT 1 FROM messages m WHERE m.conversation_id=c.id) THEN char(10) || (SELECT group_concat(text, char(10)) FROM (SELECT text FROM messages m WHERE m.conversation_id=c.id ORDER BY ordinal)) ELSE '' END FROM conversations c", operation: "repopulate search index")
            try database.execute("CREATE VIRTUAL TABLE message_search USING fts5(conversation_id UNINDEXED,message_id UNINDEXED,role UNINDEXED,timestamp UNINDEXED,body,tokenize='unicode61')", operation: "recreate message search index")
            try database.execute("CREATE TABLE media_search(conversation_id TEXT NOT NULL,message_id TEXT NOT NULL,attachment_id TEXT NOT NULL,name TEXT NOT NULL,mime_type TEXT NOT NULL,kind TEXT NOT NULL,timestamp REAL NOT NULL,width INTEGER NOT NULL DEFAULT 0,height INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(conversation_id,message_id,attachment_id)) STRICT", operation: "recreate media search index")
            try database.execute("CREATE VIRTUAL TABLE media_search_fts USING fts5(conversation_id UNINDEXED,message_id UNINDEXED,attachment_id UNINDEXED,content,tokenize='unicode61')", operation: "recreate media full-text search index")
            let messages = try database.prepare("SELECT conversation_id,id,role,created_at,text,attachments_json FROM messages ORDER BY conversation_id,ordinal", operation: "load messages for search rebuild")
            let insertMessage = try database.prepare("INSERT INTO message_search(conversation_id,message_id,role,timestamp,body) VALUES(?,?,?,?,?)", operation: "repopulate message search index")
            let insertMedia = try database.prepare("INSERT INTO media_search(conversation_id,message_id,attachment_id,name,mime_type,kind,timestamp,width,height) VALUES(?,?,?,?,?,?,?,?,?)", operation: "repopulate media search index")
            let insertMediaFTS = try database.prepare("INSERT INTO media_search_fts(conversation_id,message_id,attachment_id,content) VALUES(?,?,?,?)", operation: "repopulate media full-text search index")
            while try messages.step() == SQLITE_ROW {
                let conversationID = messages.text(0), messageID = messages.text(1), timestamp = messages.double(3)
                try insertMessage.bind(conversationID, at: 1); try insertMessage.bind(messageID, at: 2); try insertMessage.bind(messages.text(2), at: 3); try insertMessage.bind(timestamp, at: 4); try insertMessage.bind(GlobalSearchQuery.boundedBody(messages.text(4)), at: 5); _ = try insertMessage.step(); insertMessage.reset()
                let attachments = try JSONDecoder().decode([AttachmentMetadata].self, from: Data(messages.text(5).utf8))
                var indexedAttachmentIDs: Set<String> = []
                for attachment in attachments where indexedAttachmentIDs.insert(attachment.id).inserted {
                    try insertMedia.bind(conversationID, at: 1); try insertMedia.bind(messageID, at: 2); try insertMedia.bind(attachment.id, at: 3); try insertMedia.bind(attachment.filename, at: 4); try insertMedia.bind(attachment.mimeType, at: 5); try insertMedia.bind(attachment.kind.rawValue, at: 6); try insertMedia.bind(attachment.createdAt.timeIntervalSince1970, at: 7); try insertMedia.bind(0, at: 8); try insertMedia.bind(0, at: 9); _ = try insertMedia.step(); insertMedia.reset()
                    try insertMediaFTS.bind(conversationID, at: 1); try insertMediaFTS.bind(messageID, at: 2); try insertMediaFTS.bind(attachment.id, at: 3); try insertMediaFTS.bind(attachment.filename + " " + attachment.mimeType + " " + attachment.kind.rawValue, at: 4); _ = try insertMediaFTS.step(); insertMediaFTS.reset()
                }
            }
            try database.execute("CREATE INDEX idx_media_search_recency ON media_search(timestamp DESC,message_id DESC)", operation: "recreate media recency index")
            try database.execute("CREATE TABLE global_search_state(singleton INTEGER PRIMARY KEY CHECK(singleton=1),ready INTEGER NOT NULL CHECK(ready IN (0,1)),generation INTEGER NOT NULL) STRICT", operation: "recreate global search state")
            try database.execute("INSERT INTO global_search_state(singleton,ready,generation) VALUES(1,1,1)", operation: "publish rebuilt global search indexes")
        }
    }

    static func manualRebuild(database: SQLiteDatabase) throws -> PersistenceRecoveryReport {
        try rebuildIndexes(database)
        guard try check(database, pragma: "integrity_check") else { throw PersistenceError.corrupt(operation: "verify manual index rebuild") }
        let counts = try rowCounts(database)
        return .init(generation: UUID(), kind: .searchIndexRebuilt, createdAt: Date(), quarantineDirectory: nil, artifacts: [], recoveredConversations: counts.0, recoveredMessages: counts.1, rejectedRows: [], summary: "Conversation search indexes were rebuilt and verified.")
    }

    static func verifyIntegrity(_ database: SQLiteDatabase) throws {
        guard try check(database, pragma: "quick_check"), try check(database, pragma: "integrity_check") else {
            throw PersistenceError.corrupt(operation: "verify database after open")
        }
    }

    private struct Inspection {
        let authorityHealthy: Bool
        let integrityHealthy: Bool
        let searchHealthy: Bool
        let conversationCount: Int
        let messageCount: Int
    }

    private static func inspect(_ url: URL) throws -> Inspection {
        let database = try SQLiteDatabase(url: url, readOnly: true)
        try database.configureReadOnly()
        let version: Int
        do {
            let statement = try database.prepare("SELECT version FROM schema_version WHERE singleton=1", operation: "inspect schema authority")
            guard try statement.step() == SQLITE_ROW else { throw PersistenceError.recoveryRequired("schema authority is missing") }
            version = statement.int(0)
        } catch let error as PersistenceError {
            if try userTableCount(database) == 0 { return .init(authorityHealthy: true, integrityHealthy: true, searchHealthy: false, conversationCount: 0, messageCount: 0) }
            if case .corrupt = error { throw error }
            throw PersistenceError.recoveryRequired("schema authority cannot be verified")
        }
        guard version <= ConversationRepository.currentSchemaVersion else {
            throw PersistenceError.recoveryRequired("database schema \(version) is newer than supported schema \(ConversationRepository.currentSchemaVersion)")
        }
        if version < ConversationRepository.currentSchemaVersion {
            guard try check(database, pragma: "quick_check"), try check(database, pragma: "integrity_check") else {
                throw PersistenceError.recoveryRequired("a damaged legacy schema cannot be salvaged without guessing its authority")
            }
            return .init(authorityHealthy: true, integrityHealthy: true, searchHealthy: true, conversationCount: 0, messageCount: 0)
        }
        try validateCurrentSchema(database)
        let scan = scanRows(database, tolerateInvalidRows: true)
        let counts = (scan.values.count, scan.values.reduce(0) { $0 + $1.messages.count })
        let authorityHealthy = scan.rejected.isEmpty && scan.completed
        let searchHealthy = authorityHealthy && (try? validateSearch(database, expected: scan.values)) == true && (try? validateGlobalSearch(database, expected: scan.values)) == true
        return .init(authorityHealthy: authorityHealthy, integrityHealthy: (try? check(database, pragma: "integrity_check")) == true, searchHealthy: searchHealthy, conversationCount: counts.0, messageCount: counts.1)
    }

    private static func quarantineAndSalvage(databaseURL: URL, markerURL: URL, rawSnapshot: URL, sourceSchemaTrusted: Bool) throws -> PersistenceRecoveryReport {
        // A readable deletion authority is required before replacing a known
        // current-schema database. Dropping it could resurrect a deleted chat
        // through a stale process after recovery.
        let trustedSchema = sourceSchemaTrusted || (try? validateSalvageSchema(databaseURL)) == true
        let deleted: [UUID]
        let recreations: [UUID: UUID]
        let ownerEpochs: [OwnerEpoch]
        if trustedSchema {
            let source = try SQLiteDatabase(url: databaseURL, readOnly: true)
            try source.configureReadOnly()
            do {
                deleted = try readDeletedConversations(source)
                recreations = try readConversationRecreations(source)
                ownerEpochs = try readOwnerEpochs(source)
            }
            catch { throw PersistenceError.recoveryRequired("deleted conversation authority cannot be recovered") }
        } else { deleted = []; recreations = [:]; ownerEpochs = [] }
        let generation = UUID()
        let directory = databaseURL.deletingLastPathComponent()
        let quarantineRoot = directory.appending(path: "Recovery Quarantine", directoryHint: .isDirectory)
        try rejectSymlink(quarantineRoot)
        if !FileManager.default.fileExists(atPath: quarantineRoot.path) {
            try FileManager.default.createDirectory(at: quarantineRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: quarantineRoot.path)
        let quarantine = quarantineRoot.appending(path: generation.uuidString.lowercased(), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let staging = directory.appending(path: ".\(databaseURL.lastPathComponent).recovered-\(generation.uuidString.lowercased())")
        let marker = Marker(generation: generation, quarantineDirectory: quarantine.path, databaseFilename: databaseURL.lastPathComponent, stagingPath: staging.path, phase: "archiving")
        try write(marker, to: markerURL)

        var artifacts: [PersistenceQuarantineArtifact] = []
        for liveSource in companionURLs(databaseURL) {
            let source = rawSnapshot.appending(path: liveSource.lastPathComponent)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let destination = quarantine.appending(path: liveSource.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: destination)
            let bytes = try Data(contentsOf: destination)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            artifacts.append(.init(filename: destination.lastPathComponent, byteCount: bytes.count, sha256: digest))
        }
        guard !artifacts.isEmpty else { throw PersistenceError.recoveryRequired("no database bytes could be quarantined") }

        var rejected: [PersistenceRejectedRow] = []
        var recovered: [SalvageConversation] = []
        if trustedSchema {
            do {
                let source = try SQLiteDatabase(url: databaseURL, readOnly: true)
                try source.configureReadOnly()
                let scan = scanRows(source, tolerateInvalidRows: true)
                recovered = scan.values
                rejected = scan.rejected
                if !scan.completed { rejected.append(.init(table: "database", rowIdentifier: "scan", reason: "SQLite stopped before every row could be read")) }
            } catch {
                rejected.append(.init(table: "database", rowIdentifier: "open", reason: bounded(error.localizedDescription)))
            }
        } else {
            rejected.append(.init(table: "database", rowIdentifier: "schema", reason: "Schema authority was unavailable; row salvage was not attempted"))
        }

        try writeRecovered(recovered, deleted: deleted, recreations: recreations, ownerEpochs: ownerEpochs, to: staging)
        var stagedMarker = marker; stagedMarker.phase = "staged"; try write(stagedMarker, to: markerURL)
        for source in companionURLs(databaseURL) where FileManager.default.fileExists(atPath: source.path) { try FileManager.default.removeItem(at: source) }
        for companion in companionURLs(staging).dropFirst() where FileManager.default.fileExists(atPath: companion.path) { try FileManager.default.removeItem(at: companion) }
        try FileManager.default.moveItem(at: staging, to: databaseURL)
        var switchedMarker = marker; switchedMarker.phase = "switched"; try write(switchedMarker, to: markerURL)

        let report = PersistenceRecoveryReport(
            generation: generation, kind: recovered.isEmpty ? .freshDatabase : .salvaged, createdAt: Date(),
            quarantineDirectory: quarantine.path, artifacts: artifacts,
            recoveredConversations: recovered.count, recoveredMessages: recovered.reduce(0) { $0 + $1.messages.count },
            rejectedRows: rejected,
            summary: recovered.isEmpty
                ? "The damaged database was preserved in quarantine. No trustworthy rows could be recovered, so a new empty database was created."
                : "The damaged database was preserved in quarantine and valid conversation rows were recovered."
        )
        try write(report, to: quarantine.appending(path: "manifest.json"))
        try FileManager.default.removeItem(at: markerURL)
        return report
    }

    private static func validateSalvageSchema(_ url: URL) throws -> Bool {
        let database = try SQLiteDatabase(url: url, readOnly: true)
        try database.configureReadOnly()
        try validateCurrentSchema(database)
        return true
    }

    private static func scanRows(_ database: SQLiteDatabase, tolerateInvalidRows: Bool) -> (values: [SalvageConversation], rejected: [PersistenceRejectedRow], completed: Bool) {
        var rejected: [PersistenceRejectedRow] = []
        var values: [UUID: SalvageConversation] = [:]
        var completed = true
        do {
            let rows = try database.prepare("SELECT id,title,provider_id,model_id,updated_at,hidden_at,reasoning_effort,message_addresses_json,agent_binding_json FROM conversations ORDER BY rowid", operation: "scan conversations for recovery")
            while true {
                let code: Int32
                do { code = try rows.step() } catch { rejected.append(.init(table: "conversations", rowIdentifier: "scan", reason: bounded(error.localizedDescription))); completed = false; break }
                if code == SQLITE_DONE { break }
                let rawID = rows.text(0)
                do {
                    let conversation = try ConversationRepository.decodeConversationMetadata(rows)
                    values[conversation.id] = .init(value: conversation, messages: [], unreadState: nil)
                } catch {
                    rejected.append(.init(table: "conversations", rowIdentifier: bounded(rawID), reason: bounded(error.localizedDescription)))
                    if !tolerateInvalidRows { completed = false; break }
                }
            }
        } catch { rejected.append(.init(table: "conversations", rowIdentifier: "query", reason: bounded(error.localizedDescription))); completed = false }
        do {
            let rows = try database.prepare("SELECT id,role,text,created_at,attachments_json,delivery_status,delivery_error,reasoning_text,tool_activities_json,reply_to_message_id,reactions_json,transcript_cards_json,short_address,agent_message_source_json,remote_attachment_json,remote_images_json,image_gallery_layout_json,external_channel_source_json,conversation_id,ordinal FROM messages ORDER BY rowid", operation: "scan messages for recovery")
            var seenMessageIDs: Set<UUID> = []
            while true {
                let code: Int32
                do { code = try rows.step() } catch { rejected.append(.init(table: "messages", rowIdentifier: "scan", reason: bounded(error.localizedDescription))); completed = false; break }
                if code == SQLITE_DONE { break }
                let rawID = rows.text(0), rawConversationID = rows.text(18), ordinal = rows.int(19)
                do {
                    guard let conversationID = UUID(uuidString: rawConversationID), values[conversationID] != nil else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "conversation_id") }
                    guard ordinal >= 0 else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "ordinal") }
                    let message = try ConversationRepository.decodeMessage(rows)
                    if let source = message.externalChannelSource {
                        guard source.conversationID == conversationID,
                              source.owner == values[conversationID]?.value.agentBinding,
                              values.values.filter({ $0.value.agentBinding == source.owner }).count == 1 else {
                            throw PersistenceError.invalidData(table: "messages", row: rawID, field: "external_channel_source_json")
                        }
                    }
                    guard seenMessageIDs.insert(message.id).inserted else { throw PersistenceError.invalidData(table: "messages", row: rawID, field: "id") }
                    values[conversationID]?.messages.append((ordinal, message))
                } catch {
                    rejected.append(.init(table: "messages", rowIdentifier: bounded(rawID), reason: bounded(error.localizedDescription)))
                    if !tolerateInvalidRows { completed = false; break }
                }
            }
        } catch { rejected.append(.init(table: "messages", rowIdentifier: "query", reason: bounded(error.localizedDescription))); completed = false }
        do {
            let rows = try database.prepare("SELECT last_activity_at,last_viewed_at,manual_unread,unread_count,conversation_id FROM conversation_read_state", operation: "scan unread state for recovery")
            while try rows.step() == SQLITE_ROW {
                let rawID = rows.text(4)
                do {
                    guard let id = UUID(uuidString: rawID), values[id] != nil else {
                        throw PersistenceError.invalidData(table: "conversation_read_state", row: rawID, field: "conversation_id")
                    }
                    values[id]?.unreadState = try ConversationRepository.decodeUnreadState(rows, conversationID: id)
                } catch {
                    // Corruption must not silently become a claim that the user
                    // read the chat. The original bytes remain in quarantine.
                    if let id = UUID(uuidString: rawID), values[id] != nil {
                        values[id]?.unreadState = .init(isManuallyUnread: true, unreadCount: 1)
                    }
                    rejected.append(.init(table: "conversation_read_state", rowIdentifier: bounded(rawID), reason: bounded(error.localizedDescription)))
                }
            }
        } catch { rejected.append(.init(table: "conversation_read_state", rowIdentifier: "query", reason: bounded(error.localizedDescription))); completed = false }
        for id in values.keys where values[id]?.unreadState == nil {
            // Covers an absent row and a scan/query failure. Unknown is not read.
            values[id]?.unreadState = .init(isManuallyUnread: true, unreadCount: 1)
            rejected.append(.init(table: "conversation_read_state", rowIdentifier: id.uuidString, reason: "Unread state could not be recovered"))
        }
        do {
            let rows = try database.prepare("SELECT conversation_id,message_id,activity_at FROM conversation_activity_receipts", operation: "scan unread receipts for recovery")
            while try rows.step() == SQLITE_ROW {
                let rawID = rows.text(0), rawMessageID = rows.text(1)
                guard let id = UUID(uuidString: rawID), values[id] != nil,
                      let messageID = UUID(uuidString: rawMessageID), rows.double(2).isFinite else {
                    rejected.append(.init(table: "conversation_activity_receipts", rowIdentifier: bounded(rawMessageID), reason: "Invalid activity receipt")); continue
                }
                values[id]?.activityReceipts.append((messageID, Date(timeIntervalSince1970: rows.double(2))))
            }
        } catch { rejected.append(.init(table: "conversation_activity_receipts", rowIdentifier: "query", reason: bounded(error.localizedDescription))); completed = false }
        let ordered = values.values.map { item -> SalvageConversation in
            var item = item
            item.messages.sort { $0.ordinal == $1.ordinal ? $0.value.id.uuidString < $1.value.id.uuidString : $0.ordinal < $1.ordinal }
            item.value.messages = item.messages.map(\.value)
            return item
        }.sorted { $0.value.updatedAt > $1.value.updatedAt }
        return (ordered, rejected, completed)
    }

    private static func writeRecovered(_ values: [SalvageConversation], deleted: [UUID], recreations: [UUID: UUID], ownerEpochs: [OwnerEpoch], to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw PersistenceError.unsafePath(url.path) }
        let database = try SQLiteDatabase(url: url)
        try database.configure()
        try ConversationRepository.migrate(database)
        try database.transaction("write recovered conversations") {
            let retire = try database.prepare("INSERT INTO deleted_conversations(id) VALUES (?)", operation: "recover deleted conversation")
            for id in deleted { try retire.bind(id.uuidString, at: 1); _ = try retire.step(); retire.reset() }
            guard Set(recreations.keys).isSubset(of: Set(deleted)),
                  Set(deleted).subtracting(recreations.keys).isDisjoint(with: Set(values.map { $0.value.id })) else {
                throw PersistenceError.recoveryRequired("deleted conversation conflicts with recovered history")
            }
            let recreation = try database.prepare("INSERT INTO conversation_recreations(id,token) VALUES (?,?)", operation: "recover conversation incarnation")
            for (id, token) in recreations {
                try recreation.bind(id.uuidString, at: 1); try recreation.bind(token.uuidString, at: 2); _ = try recreation.step(); recreation.reset()
            }
            let conversation = try database.prepare("INSERT INTO conversations(id,title,provider_id,model_id,updated_at,hidden_at,next_message_ordinal,reasoning_effort,message_addresses_json,agent_binding_json) VALUES(?,?,?,?,?,?,?,?,?,?)", operation: "recover conversation")
            let message = try database.prepare("INSERT INTO messages(id,conversation_id,ordinal,role,text,created_at,attachments_json,delivery_status,delivery_error,reasoning_text,tool_activities_json,reply_to_message_id,reactions_json,transcript_cards_json,short_address,agent_message_source_json,remote_attachment_json,remote_images_json,image_gallery_layout_json,external_channel_source_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", operation: "recover message")
            let search = try database.prepare("INSERT INTO conversation_search(conversation_id,content) VALUES(?,?)", operation: "recover search")
            let activity = try database.prepare("INSERT OR IGNORE INTO conversation_activity_receipts(conversation_id,message_id,activity_at) VALUES(?,?,?)", operation: "recover unread receipt")
            for item in values {
                let value = item.value
                let nextOrdinal = (item.messages.map(\.ordinal).max() ?? -1) + 1
                try conversation.bind(value.id.uuidString, at: 1); try conversation.bind(value.title, at: 2); try conversation.bind(value.providerID.rawValue, at: 3); try conversation.bind(value.modelID.rawValue, at: 4); try conversation.bind(value.updatedAt.timeIntervalSince1970, at: 5); try conversation.bind(value.hiddenAt?.timeIntervalSince1970 ?? 0, at: 6); try conversation.bind(nextOrdinal, at: 7); try conversation.bind(value.reasoningEffort.rawValue, at: 8); try conversation.bind(String(decoding: JSONEncoder().encode(value.messageAddressReservations), as: UTF8.self), at: 9)
                try conversation.bind(String(decoding: JSONEncoder().encode(value.agentBinding), as: UTF8.self), at: 10)
                _ = try conversation.step(); conversation.reset()
                for row in item.messages {
                    let value = row.value
                    let attachments = try JSONEncoder().encode(value.attachments), activities = try JSONEncoder().encode(value.toolActivities), reactions = try JSONEncoder().encode(value.reactions), cards = try JSONEncoder().encode(value.transcriptCards)
                    try message.bind(value.id.uuidString, at: 1); try message.bind(item.value.id.uuidString, at: 2); try message.bind(row.ordinal, at: 3); try message.bind(value.role.rawValue, at: 4); try message.bind(value.text, at: 5); try message.bind(value.createdAt.timeIntervalSince1970, at: 6); try message.bind(String(decoding: attachments, as: UTF8.self), at: 7); try message.bind(value.deliveryStatus.rawValue, at: 8); try message.bind(value.deliveryError ?? "", at: 9); try message.bind(value.reasoningText, at: 10); try message.bind(String(decoding: activities, as: UTF8.self), at: 11); try message.bind(value.replyToMessageID?.uuidString ?? "", at: 12); try message.bind(String(decoding: reactions, as: UTF8.self), at: 13); try message.bind(String(decoding: cards, as: UTF8.self), at: 14); try message.bind(value.shortAddress ?? "", at: 15); try message.bind(String(decoding: JSONEncoder().encode(value.agentMessageSource), as: UTF8.self), at: 16); try message.bind(String(decoding: JSONEncoder().encode(value.remoteAttachment), as: UTF8.self), at: 17); try message.bind(String(decoding: JSONEncoder().encode(value.remoteImages), as: UTF8.self), at: 18); try message.bind(String(decoding: JSONEncoder().encode(value.imageGalleryLayout), as: UTF8.self), at: 19); try message.bind(String(decoding: JSONEncoder().encode(value.externalChannelSource), as: UTF8.self), at: 20); _ = try message.step(); message.reset()
                }
                try search.bind(value.id.uuidString, at: 1); try search.bind(([value.title] + value.messages.map(\.text)).joined(separator: "\n"), at: 2); _ = try search.step(); search.reset()
                try ConversationRepository.writeUnreadState(item.unreadState ?? .init(isManuallyUnread: true, unreadCount: 1), conversationID: value.id, database: database)
                for receipt in item.activityReceipts {
                    try activity.bind(value.id.uuidString, at: 1); try activity.bind(receipt.id.uuidString, at: 2)
                    try activity.bind(receipt.at.timeIntervalSince1970, at: 3); _ = try activity.step(); activity.reset()
                }
            }
            let epoch = try database.prepare("INSERT INTO conversation_owner_epochs(account_id,agent_id,epoch) VALUES(?,?,?) ON CONFLICT(account_id,agent_id) DO UPDATE SET epoch=excluded.epoch", operation: "recover conversation owner epoch")
            for saved in ownerEpochs {
                try epoch.bind(saved.accountID, at: 1); try epoch.bind(saved.agentID.uuidString, at: 2)
                try epoch.bind(saved.value, at: 3); _ = try epoch.step(); epoch.reset()
            }
            try ConversationRepository.seedUnreadHistory(database)
        }
        try database.execute("PRAGMA wal_checkpoint(TRUNCATE)", operation: "checkpoint recovered database")
        guard try check(database, pragma: "integrity_check") else { throw PersistenceError.corrupt(operation: "verify recovered database") }
    }

    private static func validateCurrentSchema(_ database: SQLiteDatabase) throws {
        let expected: [String: [String]] = [
            "conversations": ["id", "title", "provider_id", "model_id", "updated_at", "hidden_at", "next_message_ordinal", "reasoning_effort", "message_addresses_json", "agent_binding_json"],
            "messages": ["id", "conversation_id", "ordinal", "role", "text", "created_at", "attachments_json", "delivery_status", "delivery_error", "reasoning_text", "tool_activities_json", "reply_to_message_id", "reactions_json", "transcript_cards_json", "short_address", "agent_message_source_json", "remote_attachment_json", "remote_images_json", "image_gallery_layout_json", "external_channel_source_json"],
            "conversation_read_state": ["conversation_id", "last_activity_at", "last_viewed_at", "manual_unread", "unread_count"],
            "conversation_activity_receipts": ["conversation_id", "message_id", "activity_at"],
            "deleted_conversations": ["id"],
            "conversation_recreations": ["id", "token"],
            "conversation_owner_epochs": ["account_id", "agent_id", "epoch"],
        ]
        for (table, columns) in expected {
            let statement = try database.prepare("PRAGMA table_info(\(table))", operation: "validate \(table) schema")
            var actual: [String] = []
            while try statement.step() == SQLITE_ROW { actual.append(statement.text(1)) }
            guard actual == columns else { throw PersistenceError.recoveryRequired("\(table) schema does not match the trusted schema") }
        }
        let deleted = try readDeletedConversations(database)
        let recreations = try readConversationRecreations(database)
        let epochs = try readOwnerEpochs(database)
        let knownOwners = Set(epochs.map { DirectConversationAgentBinding(accountID: $0.accountID, agentID: $0.agentID) })
        let bindings = try database.prepare("SELECT agent_binding_json FROM conversations", operation: "validate conversation owner epochs")
        while try bindings.step() == SQLITE_ROW {
            if let binding = try? JSONDecoder().decode(DirectConversationAgentBinding?.self, from: Data(bindings.text(0).utf8)),
               !knownOwners.contains(binding) { throw PersistenceError.recoveryRequired("conversation owner epoch is missing") }
        }
        let trigger = try database.prepare("SELECT count(*) FROM sqlite_schema WHERE type='trigger' AND name IN ('conversation_owner_epoch_insert','conversation_owner_epoch_delete','conversation_owner_epoch_update')", operation: "validate conversation owner fences")
        guard try trigger.step() == SQLITE_ROW, trigger.int(0) == 3 else { throw PersistenceError.recoveryRequired("conversation owner fences are missing") }
        guard Set(recreations.keys).isSubset(of: Set(deleted)) else {
            throw PersistenceError.recoveryRequired("conversation incarnation has no deletion authority")
        }
        let row = try database.prepare("SELECT 1 FROM conversations WHERE id=?", operation: "validate deleted conversation authority")
        for id in deleted where recreations[id] == nil {
            try row.bind(id.uuidString, at: 1)
            guard try row.step() == SQLITE_DONE else { throw PersistenceError.recoveryRequired("deleted conversation still exists") }
            row.reset()
        }
    }

    private static func readDeletedConversations(_ database: SQLiteDatabase) throws -> [UUID] {
        let row = try database.prepare("SELECT id FROM deleted_conversations", operation: "read deleted conversation authority")
        var result: [UUID] = []
        while try row.step() == SQLITE_ROW {
            let value = row.text(0)
            guard let id = UUID(uuidString: value), id.uuidString == value else {
                throw PersistenceError.recoveryRequired("invalid deleted conversation identifier")
            }
            result.append(id)
        }
        return result
    }

    private static func readConversationRecreations(_ database: SQLiteDatabase) throws -> [UUID: UUID] {
        let row = try database.prepare("SELECT id,token FROM conversation_recreations", operation: "read conversation incarnations")
        var result: [UUID: UUID] = [:]
        while try row.step() == SQLITE_ROW {
            let rawID = row.text(0), rawToken = row.text(1)
            guard let id = UUID(uuidString: rawID), id.uuidString == rawID,
                  let token = UUID(uuidString: rawToken), token.uuidString == rawToken, result[id] == nil else {
                throw PersistenceError.recoveryRequired("invalid conversation incarnation")
            }
            result[id] = token
        }
        return result
    }

    private static func readOwnerEpochs(_ database: SQLiteDatabase) throws -> [OwnerEpoch] {
        let row = try database.prepare("SELECT account_id,agent_id,epoch FROM conversation_owner_epochs", operation: "read conversation owner epochs")
        var result: [OwnerEpoch] = []
        while try row.step() == SQLITE_ROW {
            let account = row.text(0), rawAgent = row.text(1), epoch = row.int(2)
            guard !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let agent = UUID(uuidString: rawAgent), agent.uuidString == rawAgent, epoch > 0 else {
                throw PersistenceError.recoveryRequired("invalid conversation owner epoch")
            }
            result.append(.init(accountID: account, agentID: agent, value: epoch))
        }
        return result
    }

    private static func validateSearch(_ database: SQLiteDatabase, expected: [SalvageConversation]) throws -> Bool {
        let statement = try database.prepare("SELECT conversation_id,content FROM conversation_search ORDER BY conversation_id", operation: "validate search index")
        var actual: [String: String] = [:]
        while try statement.step() == SQLITE_ROW {
            let id = statement.text(0)
            guard actual[id] == nil else { return false }
            actual[id] = statement.text(1)
        }
        let wanted = Dictionary(uniqueKeysWithValues: expected.map { ($0.value.id.uuidString, ([$0.value.title] + $0.value.messages.map(\.text)).joined(separator: "\n")) })
        return actual == wanted
    }

    private static func validateGlobalSearch(_ database: SQLiteDatabase, expected: [SalvageConversation]) throws -> Bool {
        let state = try database.prepare("SELECT ready FROM global_search_state WHERE singleton=1", operation: "validate global search readiness")
        guard try state.step() == SQLITE_ROW, state.int(0) == 1 else { return false }
        let messages = try database.prepare("SELECT conversation_id,message_id,role,timestamp,body FROM message_search ORDER BY conversation_id,message_id", operation: "validate message search")
        var actualMessages: [String: String] = [:]
        while try messages.step() == SQLITE_ROW {
            let key = messages.text(0) + "/" + messages.text(1)
            guard actualMessages[key] == nil else { return false }
            actualMessages[key] = messages.text(2) + "|" + String(messages.double(3)) + "|" + messages.text(4)
        }
        var wantedMessages: [String: String] = [:]
        var wantedMedia: Set<String> = []
        for item in expected {
            for message in item.value.messages {
                wantedMessages[item.value.id.uuidString + "/" + message.id.uuidString] = message.role.rawValue + "|" + String(message.createdAt.timeIntervalSince1970) + "|" + GlobalSearchQuery.boundedBody(message.text)
                for attachment in message.attachments { wantedMedia.insert(item.value.id.uuidString + "/" + message.id.uuidString + "/" + attachment.id) }
            }
        }
        guard actualMessages == wantedMessages else { return false }
        let media = try database.prepare("SELECT conversation_id,message_id,attachment_id FROM media_search", operation: "validate media search")
        var actualMedia: Set<String> = []
        while try media.step() == SQLITE_ROW { actualMedia.insert(media.text(0) + "/" + media.text(1) + "/" + media.text(2)) }
        guard actualMedia == wantedMedia else { return false }
        let mediaFTS = try database.prepare("SELECT conversation_id,message_id,attachment_id FROM media_search_fts", operation: "validate media full-text search")
        var actualMediaFTS: Set<String> = []
        while try mediaFTS.step() == SQLITE_ROW { actualMediaFTS.insert(mediaFTS.text(0) + "/" + mediaFTS.text(1) + "/" + mediaFTS.text(2)) }
        return actualMediaFTS == wantedMedia
    }

    private static func rowCounts(_ database: SQLiteDatabase) throws -> (Int, Int) {
        func count(_ table: String) throws -> Int {
            let statement = try database.prepare("SELECT count(*) FROM \(table)", operation: "count \(table)")
            return try statement.step() == SQLITE_ROW ? statement.int(0) : 0
        }
        return (try count("conversations"), try count("messages"))
    }

    private static func userTableCount(_ database: SQLiteDatabase) throws -> Int {
        let statement = try database.prepare("SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'", operation: "inspect user tables")
        return try statement.step() == SQLITE_ROW ? statement.int(0) : 0
    }

    private static func check(_ database: SQLiteDatabase, pragma: String) throws -> Bool {
        let statement = try database.prepare("PRAGMA \(pragma)", operation: pragma)
        var sawRow = false
        while try statement.step() == SQLITE_ROW { sawRow = true; if statement.text(0).lowercased() != "ok" { return false } }
        return sawRow
    }

    private static func resumeInterruptedIfNeeded(databaseURL: URL, markerURL: URL) throws {
        guard FileManager.default.fileExists(atPath: markerURL.path) else { return }
        try rejectSymlink(markerURL)
        let marker = try JSONDecoder().decode(Marker.self, from: Data(contentsOf: markerURL))
        let directory = databaseURL.deletingLastPathComponent().standardizedFileURL
        let quarantine = URL(fileURLWithPath: marker.quarantineDirectory, isDirectory: true).standardizedFileURL
        let quarantineRoot = directory.appending(path: "Recovery Quarantine", directoryHint: .isDirectory).standardizedFileURL
        guard quarantine.path.hasPrefix(quarantineRoot.path + "/"), marker.databaseFilename == databaseURL.lastPathComponent else { throw PersistenceError.unsafePath(markerURL.path) }
        if !FileManager.default.fileExists(atPath: databaseURL.path) {
            let archived = quarantine.appending(path: marker.databaseFilename)
            guard FileManager.default.fileExists(atPath: archived.path) else { throw PersistenceError.recoveryRequired("an interrupted recovery has no source database") }
            try FileManager.default.copyItem(at: archived, to: databaseURL)
            for suffix in ["-wal", "-shm"] {
                let source = quarantine.appending(path: marker.databaseFilename + suffix)
                let destination = URL(fileURLWithPath: databaseURL.path + suffix)
                if FileManager.default.fileExists(atPath: source.path) { try FileManager.default.copyItem(at: source, to: destination) }
            }
        }
        let staging = URL(fileURLWithPath: marker.stagingPath).standardizedFileURL
        if staging.deletingLastPathComponent() == directory, FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
        try FileManager.default.removeItem(at: markerURL)
    }

    private static func validatedDatabaseURL(_ url: URL) throws -> URL {
        guard url.isFileURL else { throw PersistenceError.unsafePath(url.absoluteString) }
        let path = url.path
        // Foundation can rewrite /private/tmp to /tmp once a file exists.
        // Validate the spelling without letting the file's presence change it.
        guard path.hasPrefix("/"), path != "/", !path.contains("//"),
              !path.utf8.contains(0), !url.pathComponents.contains("."),
              !url.pathComponents.contains("..") else { throw PersistenceError.unsafePath(path) }
        try rejectSymlink(url.deletingLastPathComponent())
        return url
    }

    private static func rejectSymlink(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { throw PersistenceError.unsafePath(url.path) }
    }

    private static func companionURLs(_ databaseURL: URL) -> [URL] {
        [databaseURL, URL(fileURLWithPath: databaseURL.path + "-wal"), URL(fileURLWithPath: databaseURL.path + "-shm")]
    }

    private static func snapshotCompanions(_ databaseURL: URL) throws -> URL {
        let directory = databaseURL.deletingLastPathComponent()
        let snapshot = directory.appending(path: ".\(databaseURL.lastPathComponent).raw-snapshot-\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for source in companionURLs(databaseURL).dropFirst() where FileManager.default.fileExists(atPath: source.path) {
                try rejectSymlink(source)
                try FileManager.default.copyItem(at: source, to: snapshot.appending(path: source.lastPathComponent))
            }
            return snapshot
        } catch {
            try? FileManager.default.removeItem(at: snapshot)
            throw error
        }
    }

    private static func ensureDatabaseSnapshot(_ databaseURL: URL, in snapshot: URL) throws {
        let destination = snapshot.appending(path: databaseURL.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        try rejectSymlink(databaseURL)
        try FileManager.default.copyItem(at: databaseURL, to: destination)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: url, options: [.atomic])
    }

    private static func bounded(_ value: String) -> String { String(value.prefix(1_000)) }
}
