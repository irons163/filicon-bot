import Foundation
import FiliconDomain
import CSQLite

public enum AttachmentIndexState: String, Sendable {
    case active
    case quarantinePending = "quarantine_pending"
    case quarantined
}

public struct AttachmentIndexBlob: Sendable, Equatable {
    public let id: String
    public let byteCount: Int64
    public let state: AttachmentIndexState
    public let quarantineAt: Date?
}

public struct AttachmentIndexUpload: Sendable, Equatable {
    public let token: UUID
    public let metadata: AttachmentMetadata
    public let stagedAt: Date
}

public struct AttachmentIndexReference: Sendable, Equatable, Hashable {
    public let blobID: String
    public let owner: AttachmentReferenceOwner

    public init(blobID: String, owner: AttachmentReferenceOwner) {
        self.blobID = blobID
        self.owner = owner
    }
}

public struct PendingGroupDocumentInput: Sendable, Equatable {
    public let owner: AttachmentReferenceOwner
    public let blobIDs: [String]
    public init(owner: AttachmentReferenceOwner, blobIDs: [String]) {
        self.owner = owner; self.blobIDs = blobIDs
    }
}

/// A small SQLite authority for attachment reachability. File movement is
/// performed by AttachmentStore; transition states make every movement
/// replayable after a process or power failure.
public actor AttachmentReferenceRepository {
    private let database: SQLiteDatabase

    public init(databaseURL: URL) throws {
        database = try SQLiteDatabase(url: databaseURL)
        try database.configure()
        try database.execute("PRAGMA synchronous = FULL", operation: "configure attachment durability")
        try database.execute("CREATE TABLE IF NOT EXISTS attachment_blobs(id TEXT PRIMARY KEY NOT NULL, byte_count INTEGER NOT NULL CHECK(byte_count >= 0), state TEXT NOT NULL CHECK(state IN ('active','quarantine_pending','quarantined')), quarantine_at REAL) STRICT", operation: "create attachment blobs")
        try database.execute("CREATE TABLE IF NOT EXISTS attachment_uploads(token TEXT PRIMARY KEY NOT NULL, blob_id TEXT NOT NULL, filename TEXT NOT NULL, mime_type TEXT NOT NULL, byte_count INTEGER NOT NULL CHECK(byte_count >= 0), kind TEXT NOT NULL, created_at REAL NOT NULL, staged_at REAL NOT NULL) STRICT", operation: "create attachment uploads")
        try database.execute("CREATE TABLE IF NOT EXISTS attachment_references(blob_id TEXT NOT NULL REFERENCES attachment_blobs(id) ON DELETE CASCADE, conversation_id TEXT NOT NULL, message_id TEXT NOT NULL, created_at REAL NOT NULL, PRIMARY KEY(blob_id,conversation_id,message_id)) STRICT", operation: "create attachment references")
        try database.execute("CREATE INDEX IF NOT EXISTS idx_attachment_reference_owner ON attachment_references(conversation_id,message_id)", operation: "index attachment owners")
        try database.execute("CREATE INDEX IF NOT EXISTS idx_attachment_blob_state ON attachment_blobs(state,quarantine_at)", operation: "index attachment states")
        try database.execute("CREATE TABLE IF NOT EXISTS pending_group_document_inputs(group_id TEXT NOT NULL,message_id TEXT NOT NULL,blob_ids TEXT NOT NULL,PRIMARY KEY(group_id,message_id)) STRICT", operation: "create pending group document inputs")
        try database.execute("CREATE TABLE IF NOT EXISTS direct_thread_draft_uploads(token TEXT PRIMARY KEY NOT NULL REFERENCES attachment_uploads(token) ON DELETE CASCADE,account_id TEXT NOT NULL,conversation_id TEXT NOT NULL,root_id TEXT NOT NULL,blob_id TEXT NOT NULL,pending_message_id TEXT NOT NULL DEFAULT '',position INTEGER NOT NULL,UNIQUE(account_id,conversation_id,root_id,blob_id)) STRICT", operation: "create direct thread draft uploads")
        try database.execute("CREATE INDEX IF NOT EXISTS idx_direct_thread_draft_scope ON direct_thread_draft_uploads(account_id,conversation_id,root_id,position)", operation: "index direct thread draft uploads")
    }

    private func validateDraftScope(_ scope: DirectThreadDraftAttachmentScope) throws {
        guard !scope.accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              scope.accountID.utf8.count <= 1_024 else {
            throw PersistenceError.invalidData(table: "direct_thread_draft_uploads", row: scope.conversationID.uuidString, field: "account_id")
        }
    }

    /// Pin an existing upload to one account and one thread. A duplicate blob
    /// is rejected without consuming the caller's independently staged token.
    public func pinDirectThreadDraftUpload(_ upload: StagedAttachment, scope: DirectThreadDraftAttachmentScope,
                                           validateBytes: @escaping @Sendable () throws -> Void = {},
                                           commit: ConversationCommitGuard = { try $0() }) throws -> Bool {
        try validateDraftScope(scope)
        var inserted = false
        try commit {
            try database.transaction("pin direct thread draft upload") {
                guard let stored = try uploadSync(token: upload.id),
                      stored.metadata.id == upload.metadata.id, stored.metadata.filename == upload.metadata.filename,
                      stored.metadata.mimeType == upload.metadata.mimeType, stored.metadata.byteCount == upload.metadata.byteCount,
                      stored.metadata.kind == upload.metadata.kind else { throw CancellationError() }
                try validateBytes()
                let duplicate = try database.prepare("SELECT 1 FROM direct_thread_draft_uploads WHERE account_id=? AND conversation_id=? AND root_id=? AND blob_id=? LIMIT 1", operation: "find direct thread draft duplicate")
                try duplicate.bind(scope.accountID, at: 1); try duplicate.bind(scope.conversationID.uuidString, at: 2)
                try duplicate.bind(scope.rootID.uuidString, at: 3); try duplicate.bind(upload.metadata.id, at: 4)
                if try duplicate.step() == SQLITE_ROW { return }
                let position = try database.prepare("SELECT COALESCE(MAX(position),-1)+1 FROM direct_thread_draft_uploads WHERE account_id=? AND conversation_id=? AND root_id=?", operation: "allocate direct thread draft position")
                try position.bind(scope.accountID, at: 1); try position.bind(scope.conversationID.uuidString, at: 2); try position.bind(scope.rootID.uuidString, at: 3)
                guard try position.step() == SQLITE_ROW else { throw PersistenceError.corrupt(operation: "allocate direct thread draft position") }
                let row = try database.prepare("INSERT INTO direct_thread_draft_uploads(token,account_id,conversation_id,root_id,blob_id,position) VALUES(?,?,?,?,?,?)", operation: "pin direct thread draft upload")
                try row.bind(upload.id.uuidString, at: 1); try row.bind(scope.accountID, at: 2); try row.bind(scope.conversationID.uuidString, at: 3)
                try row.bind(scope.rootID.uuidString, at: 4); try row.bind(upload.metadata.id, at: 5); try row.bind(position.int(0), at: 6)
                _ = try row.step(); inserted = true
            }
        }
        return inserted
    }

    public func directThreadDraftUploads(scope: DirectThreadDraftAttachmentScope, includingPending: Bool = false) throws -> [DirectThreadDraftAttachment] {
        try validateDraftScope(scope)
        let filter = includingPending ? "" : " AND d.pending_message_id=''"
        let row = try database.prepare("SELECT d.token,d.pending_message_id,u.blob_id,u.filename,u.mime_type,u.byte_count,u.kind,u.created_at,d.blob_id FROM direct_thread_draft_uploads d JOIN attachment_uploads u ON u.token=d.token WHERE d.account_id=? AND d.conversation_id=? AND d.root_id=?\(filter) ORDER BY d.position,d.token", operation: "list direct thread draft uploads")
        try row.bind(scope.accountID, at: 1); try row.bind(scope.conversationID.uuidString, at: 2); try row.bind(scope.rootID.uuidString, at: 3)
        var result: [DirectThreadDraftAttachment] = []
        while try row.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: row.text(0)), let kind = AttachmentKind(rawValue: row.text(6)), row.text(8) == row.text(2) else { throw PersistenceError.corrupt(operation: "decode direct thread draft upload") }
            let rawMessage = row.text(1)
            let pending = rawMessage.isEmpty ? nil : UUID(uuidString: rawMessage)
            guard rawMessage.isEmpty || pending != nil else { throw PersistenceError.corrupt(operation: "decode direct thread draft pending message") }
            let metadata = AttachmentMetadata(id: row.text(2), filename: row.text(3), mimeType: row.text(4), byteCount: Int64(row.int(5)), kind: kind, createdAt: Date(timeIntervalSince1970: row.double(7)))
            result.append(.init(scope: scope, upload: .init(id: token, metadata: metadata), pendingMessageID: pending))
        }
        return result
    }

    public func reserveDirectThreadDraftSend(scope: DirectThreadDraftAttachmentScope, tokens: Set<UUID>, messageID: UUID,
                                             commit: ConversationCommitGuard = { try $0() }) throws {
        try validateDraftScope(scope)
        guard !tokens.isEmpty else { return }
        try commit {
            try database.transaction("reserve direct thread draft send") {
                let row = try database.prepare("UPDATE direct_thread_draft_uploads SET pending_message_id=? WHERE token=? AND account_id=? AND conversation_id=? AND root_id=? AND pending_message_id=''", operation: "reserve direct thread draft upload")
                for token in tokens {
                    try row.bind(messageID.uuidString, at: 1); try row.bind(token.uuidString, at: 2); try row.bind(scope.accountID, at: 3)
                    try row.bind(scope.conversationID.uuidString, at: 4); try row.bind(scope.rootID.uuidString, at: 5)
                    _ = try row.step(); guard database.changes == 1 else { throw CancellationError() }; row.reset()
                }
            }
        }
    }

    public func resetDirectThreadDraftSend(scope: DirectThreadDraftAttachmentScope, tokens: Set<UUID>, messageID: UUID) throws {
        try validateDraftScope(scope)
        guard !tokens.isEmpty else { return }
        try database.transaction("reset direct thread draft send") {
            let row = try database.prepare("UPDATE direct_thread_draft_uploads SET pending_message_id='' WHERE token=? AND account_id=? AND conversation_id=? AND root_id=? AND pending_message_id=?", operation: "reset direct thread draft upload")
            for token in tokens {
                try row.bind(token.uuidString, at: 1); try row.bind(scope.accountID, at: 2); try row.bind(scope.conversationID.uuidString, at: 3)
                try row.bind(scope.rootID.uuidString, at: 4); try row.bind(messageID.uuidString, at: 5)
                _ = try row.step(); guard database.changes == 1 else { throw CancellationError() }; row.reset()
            }
        }
    }

    public func pendingDirectThreadDraftUploads() throws -> [DirectThreadDraftAttachment] {
        try listDirectThreadDraftUploads(pendingOnly: true)
    }

    public func allDirectThreadDraftUploads() throws -> [DirectThreadDraftAttachment] {
        try listDirectThreadDraftUploads(pendingOnly: false)
    }

    private func listDirectThreadDraftUploads(pendingOnly: Bool) throws -> [DirectThreadDraftAttachment] {
        let filter = pendingOnly ? " WHERE d.pending_message_id<>''" : ""
        let row = try database.prepare("SELECT d.account_id,d.conversation_id,d.root_id,d.token,d.pending_message_id,d.blob_id,u.blob_id,u.filename,u.mime_type,u.byte_count,u.kind,u.created_at FROM direct_thread_draft_uploads d JOIN attachment_uploads u ON u.token=d.token\(filter) ORDER BY d.account_id,d.conversation_id,d.root_id,d.pending_message_id,d.position,d.token", operation: "list direct thread draft uploads")
        var result: [DirectThreadDraftAttachment] = []
        while try row.step() == SQLITE_ROW {
            let rawMessage = row.text(4), messageID = rawMessage.isEmpty ? nil : UUID(uuidString: rawMessage)
            guard let conversationID = UUID(uuidString: row.text(1)), let rootID = UUID(uuidString: row.text(2)),
                  let token = UUID(uuidString: row.text(3)), (rawMessage.isEmpty || messageID != nil),
                  row.text(5) == row.text(6), let kind = AttachmentKind(rawValue: row.text(10)) else {
                throw PersistenceError.corrupt(operation: "decode pending direct thread draft upload")
            }
            let scope = DirectThreadDraftAttachmentScope(accountID: row.text(0), conversationID: conversationID, rootID: rootID)
            try validateDraftScope(scope)
            let metadata = AttachmentMetadata(id: row.text(6), filename: row.text(7), mimeType: row.text(8), byteCount: Int64(row.int(9)), kind: kind, createdAt: Date(timeIntervalSince1970: row.double(11)))
            result.append(.init(scope: scope, upload: .init(id: token, metadata: metadata), pendingMessageID: messageID))
        }
        return result
    }

    public func directThreadDraftUploads(conversationID: UUID, rootID: UUID? = nil) throws -> [StagedAttachment] {
        let filter = rootID == nil ? "" : " AND root_id=?"
        let rows = try database.prepare("SELECT token FROM direct_thread_draft_uploads WHERE conversation_id=?\(filter) ORDER BY token", operation: "list direct thread draft cleanup")
        try rows.bind(conversationID.uuidString, at: 1)
        if let rootID { try rows.bind(rootID.uuidString, at: 2) }
        var result: [StagedAttachment] = []
        while try rows.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: rows.text(0)), let upload = try uploadSync(token: token) else { throw PersistenceError.corrupt(operation: "decode direct thread draft cleanup") }
            result.append(.init(id: token, metadata: upload.metadata))
        }
        return result
    }

    public func beginGroupDocumentInput(_ input: PendingGroupDocumentInput) throws {
        guard !input.blobIDs.isEmpty, input.blobIDs.count <= 4, Set(input.blobIDs).count == input.blobIDs.count,
              input.blobIDs.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) else {
            throw PersistenceError.invalidData(table: "pending_group_document_inputs", row: input.owner.messageID.uuidString, field: "blob_ids")
        }
        try database.transaction("begin group document input") {
            let count = try database.prepare("SELECT COUNT(*) FROM pending_group_document_inputs", operation: "count pending group document inputs")
            guard try count.step() == SQLITE_ROW, count.int(0) < 128 else {
                throw PersistenceError.invalidData(table: "pending_group_document_inputs", row: "capacity", field: "count")
            }
            let encoded = try JSONEncoder().encode(input.blobIDs)
            let statement = try database.prepare("INSERT INTO pending_group_document_inputs(group_id,message_id,blob_ids) VALUES(?,?,?)", operation: "begin group document input")
            try statement.bind(input.owner.conversationID.uuidString, at: 1)
            try statement.bind(input.owner.messageID.uuidString, at: 2)
            try statement.bind(String(decoding: encoded, as: UTF8.self), at: 3)
            _ = try statement.step()
        }
    }

    public func pendingGroupDocumentInputs() throws -> [PendingGroupDocumentInput] {
        let statement = try database.prepare("SELECT group_id,message_id,blob_ids FROM pending_group_document_inputs ORDER BY group_id,message_id LIMIT 129", operation: "list pending group document inputs")
        var result: [PendingGroupDocumentInput] = []
        while try statement.step() == SQLITE_ROW {
            guard let groupID = UUID(uuidString: statement.text(0)), let messageID = UUID(uuidString: statement.text(1)),
                  let ids = try? JSONDecoder().decode([String].self, from: Data(statement.text(2).utf8)),
                  !ids.isEmpty, ids.count <= 4, Set(ids).count == ids.count,
                  ids.allSatisfy({ $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }) else {
                throw PersistenceError.corrupt(operation: "decode pending group document input")
            }
            result.append(.init(owner: .init(conversationID: groupID, messageID: messageID), blobIDs: ids))
            guard result.count <= 128 else { throw PersistenceError.corrupt(operation: "too many pending group document inputs") }
        }
        return result
    }

    public func finishGroupDocumentInput(_ input: PendingGroupDocumentInput) throws {
        let encoded = try JSONEncoder().encode(input.blobIDs)
        let statement = try database.prepare("DELETE FROM pending_group_document_inputs WHERE group_id=? AND message_id=? AND blob_ids=?", operation: "finish group document input")
        try statement.bind(input.owner.conversationID.uuidString, at: 1)
        try statement.bind(input.owner.messageID.uuidString, at: 2)
        try statement.bind(String(decoding: encoded, as: UTF8.self), at: 3)
        _ = try statement.step()
        guard database.changes == 1 else { throw CancellationError() }
    }

    public func registerUpload(_ upload: StagedAttachment, stagedAt: Date,
        validateBytes: @Sendable () throws -> Void = {}) throws {
        try database.transaction("register attachment upload") {
            try validateBytes()
            try insertUpload(upload, stagedAt: stagedAt)
        }
    }

    private func insertUpload(_ upload: StagedAttachment, stagedAt: Date) throws {
        let statement = try database.prepare("INSERT INTO attachment_uploads(token,blob_id,filename,mime_type,byte_count,kind,created_at,staged_at) VALUES(?,?,?,?,?,?,?,?)", operation: "register attachment upload")
        try statement.bind(upload.id.uuidString, at: 1)
        try statement.bind(upload.metadata.id, at: 2)
        try statement.bind(upload.metadata.filename, at: 3)
        try statement.bind(upload.metadata.mimeType, at: 4)
        try statement.bind(Int(upload.metadata.byteCount), at: 5)
        try statement.bind(upload.metadata.kind.rawValue, at: 6)
        try statement.bind(upload.metadata.createdAt.timeIntervalSince1970, at: 7)
        try statement.bind(stagedAt.timeIntervalSince1970, at: 8)
        _ = try statement.step()
    }

    public func upload(token: UUID) throws -> AttachmentIndexUpload? {
        let s = try database.prepare("SELECT blob_id,filename,mime_type,byte_count,kind,created_at,staged_at FROM attachment_uploads WHERE token=?", operation: "load attachment upload")
        try s.bind(token.uuidString, at: 1)
        guard try s.step() == SQLITE_ROW, let kind = AttachmentKind(rawValue: s.text(4)) else { return nil }
        return AttachmentIndexUpload(token: token, metadata: .init(id: s.text(0), filename: s.text(1), mimeType: s.text(2), byteCount: Int64(s.int(3)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(5))), stagedAt: Date(timeIntervalSince1970: s.double(6)))
    }

    public func uploads() throws -> [AttachmentIndexUpload] {
        let s = try database.prepare("SELECT token,blob_id,filename,mime_type,byte_count,kind,created_at,staged_at FROM attachment_uploads ORDER BY token", operation: "list attachment uploads")
        var result: [AttachmentIndexUpload] = []
        while try s.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: s.text(0)), let kind = AttachmentKind(rawValue: s.text(5)) else { continue }
            result.append(.init(token: token, metadata: .init(id: s.text(1), filename: s.text(2), mimeType: s.text(3), byteCount: Int64(s.int(4)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(6))), stagedAt: Date(timeIntervalSince1970: s.double(7))))
        }
        return result
    }

    /// Removes a staged token and durably records the intent to quarantine its
    /// blob if no other upload or message still reaches it.
    @discardableResult
    public func abortUpload(token: UUID, now: Date) throws -> AttachmentMetadata? {
        try database.transaction("abort attachment upload") {
            guard let upload = try uploadSync(token: token) else { return nil }
            let s = try database.prepare("DELETE FROM attachment_uploads WHERE token=?", operation: "abort attachment upload")
            try s.bind(token.uuidString, at: 1); _ = try s.step()
            if try referenceCountSync(blobID: upload.metadata.id) == 0 && uploadCountSync(blobID: upload.metadata.id) == 0 {
                try upsertBlob(upload.metadata, state: .quarantinePending, quarantineAt: now)
            }
            return upload.metadata
        }
    }

    /// Expiry must check the durable pin in the same transaction as deletion;
    /// a pin admitted after an earlier inventory read cannot be swept.
    @discardableResult
    public func abortExpiredUnpinnedUpload(token: UUID, stagedBefore: Date, now: Date) throws -> AttachmentMetadata? {
        try database.transaction("expire unpinned attachment upload") {
            guard let upload = try uploadSync(token: token), upload.stagedAt <= stagedBefore else { return nil }
            let pinned = try database.prepare("SELECT 1 FROM direct_thread_draft_uploads WHERE token=? LIMIT 1", operation: "check direct thread draft pin")
            try pinned.bind(token.uuidString, at: 1)
            guard try pinned.step() != SQLITE_ROW else { return nil }
            let row = try database.prepare("DELETE FROM attachment_uploads WHERE token=?", operation: "expire attachment upload")
            try row.bind(token.uuidString, at: 1); _ = try row.step()
            if try referenceCountSync(blobID: upload.metadata.id) == 0 && uploadCountSync(blobID: upload.metadata.id) == 0 {
                try upsertBlob(upload.metadata, state: .quarantinePending, quarantineAt: now)
            }
            return upload.metadata
        }
    }

    /// Validate the persisted token snapshot before changing ownership. A
    /// failure leaves the upload available for repair and a later retry.
    public func commitUpload(token: UUID, owner: AttachmentReferenceOwner, now: Date,
        validateBytes: @Sendable (AttachmentMetadata) throws -> Void = { _ in }) throws -> AttachmentMetadata {
        try database.transaction("commit attachment upload") {
            guard let upload = try uploadSync(token: token) else { throw PersistenceError.corrupt(operation: "missing attachment upload") }
            if let existing = try blobSync(id: upload.metadata.id), existing.byteCount != upload.metadata.byteCount {
                throw PersistenceError.corrupt(operation: "attachment digest has conflicting size")
            }
            try validateBytes(upload.metadata)
            try upsertBlob(upload.metadata, state: .active, quarantineAt: nil)
            try insertReference(blobID: upload.metadata.id, owner: owner, now: now)
            let remove = try database.prepare("DELETE FROM attachment_uploads WHERE token=?", operation: "finish attachment upload")
            try remove.bind(token.uuidString, at: 1); _ = try remove.step()
            return upload.metadata
        }
    }

    public func addReference(metadata: AttachmentMetadata, owner: AttachmentReferenceOwner, now: Date,
        validateBytes: @Sendable () throws -> Void = {}) throws {
        try database.transaction("add attachment reference") {
            try validateBytes()
            if let existing = try blobSync(id: metadata.id), existing.byteCount != metadata.byteCount {
                throw PersistenceError.corrupt(operation: "attachment digest has conflicting size")
            }
            try upsertBlob(metadata, state: .active, quarantineAt: nil)
            try insertReference(blobID: metadata.id, owner: owner, now: now)
        }
    }

    /// Returns true when the blob became unreachable and needs a file move.
    public func removeReference(blobID: String, owner: AttachmentReferenceOwner, now: Date) throws -> Bool {
        try database.transaction("remove attachment reference") {
            let remove = try database.prepare("DELETE FROM attachment_references WHERE blob_id=? AND conversation_id=? AND message_id=?", operation: "remove attachment reference")
            try remove.bind(blobID, at: 1); try remove.bind(owner.conversationID.uuidString, at: 2); try remove.bind(owner.messageID.uuidString, at: 3); _ = try remove.step()
            let removedReference = database.changes > 0
            let count = try referenceCountSync(blobID: blobID)
            let uploadCount = try uploadCountSync(blobID: blobID)
            if count == 0 && uploadCount == 0 {
                // Replaying an already completed removal must not begin a
                // new grace period. Pending file work remains retryable.
                if !removedReference, try blobSync(id: blobID)?.state == .quarantined { return false }
                let mark = try database.prepare("UPDATE attachment_blobs SET state='quarantine_pending',quarantine_at=? WHERE id=?", operation: "mark attachment quarantine pending")
                try mark.bind(now.timeIntervalSince1970, at: 1); try mark.bind(blobID, at: 2); _ = try mark.step()
            }
            return count == 0 && uploadCount == 0
        }
    }

    public func isReferenced(blobID: String, owner: AttachmentReferenceOwner) throws -> Bool {
        let s = try database.prepare("SELECT 1 FROM attachment_references WHERE blob_id=? AND conversation_id=? AND message_id=?", operation: "authorize attachment read")
        try s.bind(blobID, at: 1); try s.bind(owner.conversationID.uuidString, at: 2); try s.bind(owner.messageID.uuidString, at: 3)
        return try s.step() == SQLITE_ROW
    }

    public func references(owner: AttachmentReferenceOwner) throws -> [AttachmentIndexReference] {
        let s = try database.prepare("SELECT blob_id FROM attachment_references WHERE conversation_id=? AND message_id=? ORDER BY blob_id", operation: "list message attachment references")
        try s.bind(owner.conversationID.uuidString, at: 1); try s.bind(owner.messageID.uuidString, at: 2)
        var result: [AttachmentIndexReference] = []
        while try s.step() == SQLITE_ROW { result.append(.init(blobID: s.text(0), owner: owner)) }
        return result
    }

    /// Removes every attachment owned by a message in one transaction and
    /// returns blobs which became unreachable and need their file quarantined.
    public func removeReferences(owner: AttachmentReferenceOwner, now: Date) throws -> [String] {
        try database.transaction("remove message attachment references") {
            let ids = try referencesSync(conversationID: owner.conversationID.uuidString, messageID: owner.messageID.uuidString)
            let remove = try database.prepare("DELETE FROM attachment_references WHERE conversation_id=? AND message_id=?", operation: "remove message attachment references")
            try remove.bind(owner.conversationID.uuidString, at: 1); try remove.bind(owner.messageID.uuidString, at: 2); _ = try remove.step()
            return try markUnreachablePending(ids: ids, now: now)
        }
    }

    /// Conversation deletion hook for callers which delete transcript rows in
    /// bulk. Blob ids are returned for replayable file movement.
    public func removeReferences(conversationID: UUID, now: Date) throws -> [String] {
        try database.transaction("remove conversation attachment references") {
            let ids = try referencesSync(conversationID: conversationID.uuidString, messageID: nil)
            let remove = try database.prepare("DELETE FROM attachment_references WHERE conversation_id=?", operation: "remove conversation attachment references")
            try remove.bind(conversationID.uuidString, at: 1); _ = try remove.step()
            return try markUnreachablePending(ids: ids, now: now)
        }
    }

    public func referenceCount(blobID: String) throws -> Int { try referenceCountSync(blobID: blobID) }

    public func blob(id: String) throws -> AttachmentIndexBlob? {
        let s = try database.prepare("SELECT byte_count,state,quarantine_at FROM attachment_blobs WHERE id=?", operation: "load attachment blob")
        try s.bind(id, at: 1)
        guard try s.step() == SQLITE_ROW, let state = AttachmentIndexState(rawValue: s.text(1)) else { return nil }
        let timestamp = s.double(2)
        return .init(id: id, byteCount: Int64(s.int(0)), state: state, quarantineAt: timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil)
    }

    public func blobs() throws -> [AttachmentIndexBlob] {
        let s = try database.prepare("SELECT id,byte_count,state,quarantine_at FROM attachment_blobs ORDER BY id", operation: "list attachment blobs")
        var result: [AttachmentIndexBlob] = []
        while try s.step() == SQLITE_ROW {
            guard let state = AttachmentIndexState(rawValue: s.text(2)) else { continue }
            let timestamp = s.double(3)
            result.append(.init(id: s.text(0), byteCount: Int64(s.int(1)), state: state, quarantineAt: timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil))
        }
        return result
    }

    public func markQuarantined(id: String, at date: Date) throws {
        let s = try database.prepare("UPDATE attachment_blobs SET state='quarantined',quarantine_at=? WHERE id=?", operation: "finish attachment quarantine")
        try s.bind(date.timeIntervalSince1970, at: 1); try s.bind(id, at: 2); _ = try s.step()
    }

    public func markActive(id: String) throws {
        let s = try database.prepare("UPDATE attachment_blobs SET state='active',quarantine_at=NULL WHERE id=?", operation: "restore attachment")
        try s.bind(id, at: 1); _ = try s.step()
    }

    public func markActiveIfReachable(id: String) throws -> Bool {
        let statement = try database.prepare("UPDATE attachment_blobs SET state='active',quarantine_at=NULL WHERE id=? AND (EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) OR EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?))", operation: "restore reachable attachment")
        try statement.bind(id, at: 1); try statement.bind(id, at: 2); try statement.bind(id, at: 3)
        _ = try statement.step()
        return database.changes == 1
    }

    public func markQuarantinedIfUnreachable(id: String, at date: Date) throws -> Bool {
        // A later file-move callback may finish the same transition again.
        // Keep its first completed deadline; a new pending transition resets it.
        // An older inventory timestamp cannot precede the current pending marker.
        let statement = try database.prepare("UPDATE attachment_blobs SET state='quarantined',quarantine_at=CASE WHEN state='quarantined' AND quarantine_at IS NOT NULL THEN quarantine_at ELSE MAX(COALESCE(quarantine_at,?),?) END WHERE id=? AND NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?)", operation: "finish unreachable attachment quarantine")
        try statement.bind(date.timeIntervalSince1970, at: 1)
        try statement.bind(date.timeIntervalSince1970, at: 2)
        try statement.bind(id, at: 3); try statement.bind(id, at: 4); try statement.bind(id, at: 5)
        _ = try statement.step()
        return database.changes == 1
    }

    /// Adopts only a still-unindexed orphan. A newer index or staged owner
    /// must survive a maintenance inventory captured before its creation.
    @discardableResult
    public func recordUnindexedBlob(id: String, byteCount: Int64, at date: Date) throws -> Bool {
        let s = try database.prepare("INSERT INTO attachment_blobs(id,byte_count,state,quarantine_at) SELECT ?,?,'quarantined',? WHERE NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?) ON CONFLICT(id) DO NOTHING", operation: "record unindexed attachment")
        try s.bind(id, at: 1); try s.bind(Int(byteCount), at: 2); try s.bind(date.timeIntervalSince1970, at: 3)
        try s.bind(id, at: 4); try s.bind(id, at: 5); _ = try s.step()
        return database.changes == 1
    }

    public func deleteBlobRecord(id: String) throws {
        let s = try database.prepare("DELETE FROM attachment_blobs WHERE id=? AND NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?)", operation: "delete unreachable attachment blob record")
        try s.bind(id, at: 1); try s.bind(id, at: 2); try s.bind(id, at: 3); _ = try s.step()
    }

    /// Recheck the observed index and both file namespaces before retiring a
    /// missing blob. Ownership admission waits for this writer transaction,
    /// so a later upload/abort cannot lose its new quarantine deadline.
    public func retireMissingBlob(_ observed: AttachmentIndexBlob,
        isMissing: @Sendable () throws -> Bool) throws -> Bool {
        try database.transaction("retire missing attachment") {
            guard try blobSync(id: observed.id) == observed,
                  try referenceCountSync(blobID: observed.id) == 0,
                  try uploadCountSync(blobID: observed.id) == 0 else { return false }
            guard try isMissing() else { return false }
            try deleteBlobRecord(id: observed.id)
            return database.changes == 1
        }
    }

    /// Revalidates a collected snapshot immediately before crossing to the file store.
    public func matchesUnreachableQuarantine(id: String, quarantinedAt date: Date) throws -> Bool {
        let statement = try database.prepare("SELECT 1 FROM attachment_blobs WHERE id=? AND state='quarantined' AND quarantine_at=? AND NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?)", operation: "revalidate quarantined attachment before file deletion")
        try statement.bind(id, at: 1); try statement.bind(date.timeIntervalSince1970, at: 2)
        try statement.bind(id, at: 3); try statement.bind(id, at: 4)
        return try statement.step() == SQLITE_ROW
    }

    /// Keeps the eligibility read, synchronous file operation and retirement
    /// in one writer transaction, excluding concurrent ownership admission.
    public func collectQuarantinedBlob(id: String, quarantinedAt date: Date,
        deleteFile: @Sendable () throws -> Void) throws -> Bool {
        try database.transaction("collect quarantined attachment") {
            guard try matchesUnreachableQuarantine(id: id, quarantinedAt: date) else { return false }
            try deleteFile()
            return try deleteQuarantinedBlobRecord(id: id, quarantinedAt: date)
        }
    }

    /// Retires only the completed quarantine observed before file deletion;
    /// a newer transition or current owner keeps its index and storage charge.
    public func deleteQuarantinedBlobRecord(id: String, quarantinedAt date: Date) throws -> Bool {
        let statement = try database.prepare("DELETE FROM attachment_blobs WHERE id=? AND state='quarantined' AND quarantine_at=? AND NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?)", operation: "retire observed quarantined attachment")
        try statement.bind(id, at: 1); try statement.bind(date.timeIntervalSince1970, at: 2)
        try statement.bind(id, at: 3); try statement.bind(id, at: 4); _ = try statement.step()
        return database.changes == 1
    }

    public func usage() throws -> AttachmentStorageUsage {
        let s = try database.prepare("""
        SELECT
          COALESCE((SELECT SUM(byte_count) FROM attachment_blobs WHERE state='active'),0),
          COALESCE((SELECT SUM(byte_count) FROM attachment_blobs WHERE state!='active'),0),
          COALESCE((SELECT SUM(byte_count) FROM (SELECT blob_id,MAX(byte_count) AS byte_count FROM attachment_uploads u WHERE NOT EXISTS(SELECT 1 FROM attachment_blobs b WHERE b.id=u.blob_id) GROUP BY blob_id)),0),
          (SELECT COUNT(*) FROM (SELECT id FROM attachment_blobs UNION SELECT blob_id FROM attachment_uploads))
        """, operation: "calculate attachment storage usage")
        guard try s.step() == SQLITE_ROW else { return .init(activeBytes: 0, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 0) }
        return .init(activeBytes: Int64(s.int(0)), quarantinedBytes: Int64(s.int(1)), stagedBytes: Int64(s.int(2)), uniqueBlobCount: s.int(3))
    }

    private func uploadSync(token: UUID) throws -> AttachmentIndexUpload? {
        let s = try database.prepare("SELECT blob_id,filename,mime_type,byte_count,kind,created_at,staged_at FROM attachment_uploads WHERE token=?", operation: "load attachment upload")
        try s.bind(token.uuidString, at: 1)
        guard try s.step() == SQLITE_ROW, let kind = AttachmentKind(rawValue: s.text(4)) else { return nil }
        return .init(token: token, metadata: .init(id: s.text(0), filename: s.text(1), mimeType: s.text(2), byteCount: Int64(s.int(3)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(5))), stagedAt: Date(timeIntervalSince1970: s.double(6)))
    }

    private func blobSync(id: String) throws -> AttachmentIndexBlob? {
        let s = try database.prepare("SELECT byte_count,state,quarantine_at FROM attachment_blobs WHERE id=?", operation: "load attachment blob")
        try s.bind(id, at: 1)
        guard try s.step() == SQLITE_ROW, let state = AttachmentIndexState(rawValue: s.text(1)) else { return nil }
        let timestamp = s.double(2)
        return .init(id: id, byteCount: Int64(s.int(0)), state: state, quarantineAt: timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil)
    }

    private func upsertBlob(_ metadata: AttachmentMetadata, state: AttachmentIndexState, quarantineAt: Date?) throws {
        let s = try database.prepare("INSERT INTO attachment_blobs(id,byte_count,state,quarantine_at) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET byte_count=excluded.byte_count,state=excluded.state,quarantine_at=excluded.quarantine_at", operation: "upsert attachment blob")
        try s.bind(metadata.id, at: 1); try s.bind(Int(metadata.byteCount), at: 2); try s.bind(state.rawValue, at: 3); try s.bind(quarantineAt?.timeIntervalSince1970 ?? 0, at: 4); _ = try s.step()
    }

    private func insertReference(blobID: String, owner: AttachmentReferenceOwner, now: Date) throws {
        let s = try database.prepare("INSERT OR IGNORE INTO attachment_references(blob_id,conversation_id,message_id,created_at) VALUES(?,?,?,?)", operation: "insert attachment reference")
        try s.bind(blobID, at: 1); try s.bind(owner.conversationID.uuidString, at: 2); try s.bind(owner.messageID.uuidString, at: 3); try s.bind(now.timeIntervalSince1970, at: 4); _ = try s.step()
    }

    private func referenceCountSync(blobID: String) throws -> Int {
        let s = try database.prepare("SELECT COUNT(*) FROM attachment_references WHERE blob_id=?", operation: "count attachment references")
        try s.bind(blobID, at: 1); return try s.step() == SQLITE_ROW ? s.int(0) : 0
    }


    private func uploadCountSync(blobID: String) throws -> Int {
        let s = try database.prepare("SELECT COUNT(*) FROM attachment_uploads WHERE blob_id=?", operation: "count attachment uploads")
        try s.bind(blobID, at: 1); return try s.step() == SQLITE_ROW ? s.int(0) : 0
    }

    private func referencesSync(conversationID: String, messageID: String?) throws -> [String] {
        let sql = messageID == nil
            ? "SELECT DISTINCT blob_id FROM attachment_references WHERE conversation_id=? ORDER BY blob_id"
            : "SELECT DISTINCT blob_id FROM attachment_references WHERE conversation_id=? AND message_id=? ORDER BY blob_id"
        let s = try database.prepare(sql, operation: "list attachment references")
        try s.bind(conversationID, at: 1)
        if let messageID { try s.bind(messageID, at: 2) }
        var ids: [String] = []
        while try s.step() == SQLITE_ROW { ids.append(s.text(0)) }
        return ids
    }

    private func markUnreachablePending(ids: [String], now: Date) throws -> [String] {
        var unreachable: [String] = []
        for id in ids where try referenceCountSync(blobID: id) == 0 && uploadCountSync(blobID: id) == 0 {
            let mark = try database.prepare("UPDATE attachment_blobs SET state='quarantine_pending',quarantine_at=? WHERE id=?", operation: "mark attachment quarantine pending")
            try mark.bind(now.timeIntervalSince1970, at: 1); try mark.bind(id, at: 2); _ = try mark.step()
            unreachable.append(id)
        }
        return unreachable
    }
}
