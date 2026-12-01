import Foundation
import Darwin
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
    public let ownerProcessID: Int32?
}

public struct AttachmentIndexReference: Sendable, Equatable, Hashable {
    public let blobID: String
    public let owner: AttachmentReferenceOwner

    public init(blobID: String, owner: AttachmentReferenceOwner) {
        self.blobID = blobID
        self.owner = owner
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
        try database.transaction("migrate attachment upload owners") {
            let columns = try database.prepare("PRAGMA table_info(attachment_uploads)", operation: "inspect attachment upload columns")
            var hasOwner = false
            while try columns.step() == SQLITE_ROW { if columns.text(1) == "owner_process_id" { hasOwner = true } }
            if !hasOwner {
                try database.execute("ALTER TABLE attachment_uploads ADD COLUMN owner_process_id INTEGER NOT NULL DEFAULT 0 CHECK(owner_process_id >= 0)", operation: "add attachment upload owner")
            }
        }
        try database.execute("CREATE TABLE IF NOT EXISTS attachment_references(blob_id TEXT NOT NULL REFERENCES attachment_blobs(id) ON DELETE CASCADE, conversation_id TEXT NOT NULL, message_id TEXT NOT NULL, created_at REAL NOT NULL, PRIMARY KEY(blob_id,conversation_id,message_id)) STRICT", operation: "create attachment references")
        try database.execute("CREATE TABLE IF NOT EXISTS attachment_draft_uploads(token TEXT PRIMARY KEY NOT NULL REFERENCES attachment_uploads(token) ON DELETE CASCADE, account_id TEXT NOT NULL CHECK(length(account_id)>0), conversation_id TEXT NOT NULL, sending_message_id TEXT, sending_process_id INTEGER, sending_start_seconds INTEGER, sending_start_microseconds INTEGER) STRICT", operation: "create attachment draft uploads")
        try database.transaction("migrate attachment draft sends") {
            let columns = try database.prepare("PRAGMA table_info(attachment_draft_uploads)", operation: "inspect attachment draft columns")
            var names = Set<String>()
            while try columns.step() == SQLITE_ROW { names.insert(columns.text(1)) }
            if !names.contains("sending_process_id") {
                try database.execute("ALTER TABLE attachment_draft_uploads ADD COLUMN sending_process_id INTEGER", operation: "add attachment draft send process")
            }
            if !names.contains("sending_start_seconds") {
                try database.execute("ALTER TABLE attachment_draft_uploads ADD COLUMN sending_start_seconds INTEGER", operation: "add attachment draft send start seconds")
            }
            if !names.contains("sending_start_microseconds") {
                try database.execute("ALTER TABLE attachment_draft_uploads ADD COLUMN sending_start_microseconds INTEGER", operation: "add attachment draft send start microseconds")
            }
        }
        try database.execute("CREATE INDEX IF NOT EXISTS idx_attachment_draft_owner ON attachment_draft_uploads(account_id,conversation_id)", operation: "index attachment draft owners")
        try database.execute("CREATE INDEX IF NOT EXISTS idx_attachment_reference_owner ON attachment_references(conversation_id,message_id)", operation: "index attachment owners")
        try database.execute("CREATE INDEX IF NOT EXISTS idx_attachment_blob_state ON attachment_blobs(state,quarantine_at)", operation: "index attachment states")
    }

    public func registerUpload(_ upload: StagedAttachment, stagedAt: Date) throws {
        try registerUploadSync(upload, stagedAt: stagedAt)
    }

    private func registerUploadSync(_ upload: StagedAttachment, stagedAt: Date) throws {
        let statement = try database.prepare("INSERT INTO attachment_uploads(token,blob_id,filename,mime_type,byte_count,kind,created_at,staged_at,owner_process_id) VALUES(?,?,?,?,?,?,?,?,?)", operation: "register attachment upload")
        try statement.bind(upload.id.uuidString, at: 1)
        try statement.bind(upload.metadata.id, at: 2)
        try statement.bind(upload.metadata.filename, at: 3)
        try statement.bind(upload.metadata.mimeType, at: 4)
        try statement.bind(Int(upload.metadata.byteCount), at: 5)
        try statement.bind(upload.metadata.kind.rawValue, at: 6)
        try statement.bind(upload.metadata.createdAt.timeIntervalSince1970, at: 7)
        try statement.bind(stagedAt.timeIntervalSince1970, at: 8)
        try statement.bind(Int(getpid()), at: 9)
        _ = try statement.step()
    }

    /// Preserve a message-owned blob as a draft before removing that message.
    /// The new upload and its send marker must appear in one transaction, so a
    /// crash before message removal cannot create a duplicate unsent draft.
    public func cloneReferenceAsDraft(_ metadata: AttachmentMetadata, messageOwner: AttachmentReferenceOwner,
                                      draftOwner: AttachmentDraftOwner, now: Date) throws -> StagedAttachment {
        try database.transaction("preserve attachment during send rollback") {
            guard draftOwner.isValid, draftOwner.conversationID == messageOwner.conversationID,
                  try isReferenced(blobID: metadata.id, owner: messageOwner),
                  let blob = try blobSync(id: metadata.id), blob.byteCount == metadata.byteCount else {
                throw PersistenceError.corrupt(operation: "attachment draft rollback reference mismatch")
            }
            let upload = StagedAttachment(id: UUID(), metadata: metadata)
            try registerUploadSync(upload, stagedAt: now)
            let identity = AttachmentSendProcessIdentity.capture(pid: getpid())
            let statement = try database.prepare("INSERT INTO attachment_draft_uploads(token,account_id,conversation_id,sending_message_id,sending_process_id,sending_start_seconds,sending_start_microseconds) VALUES(?,?,?,?,?,?,?)", operation: "preserve attachment draft during rollback")
            try statement.bind(upload.id.uuidString, at: 1); try statement.bind(draftOwner.accountID, at: 2)
            try statement.bind(draftOwner.conversationID.uuidString, at: 3)
            try statement.bind(messageOwner.messageID.uuidString, at: 4); try statement.bind(Int(getpid()), at: 5)
            try statement.bindOptional(identity.map { Int($0.startSeconds) }, at: 6)
            try statement.bindOptional(identity.map { Int($0.startMicroseconds) }, at: 7)
            _ = try statement.step()
            return upload
        }
    }

    public func upload(token: UUID) throws -> AttachmentIndexUpload? {
        let s = try database.prepare("SELECT blob_id,filename,mime_type,byte_count,kind,created_at,staged_at,owner_process_id FROM attachment_uploads WHERE token=?", operation: "load attachment upload")
        try s.bind(token.uuidString, at: 1)
        guard try s.step() == SQLITE_ROW, let kind = AttachmentKind(rawValue: s.text(4)) else { return nil }
        return AttachmentIndexUpload(token: token, metadata: .init(id: s.text(0), filename: s.text(1), mimeType: s.text(2), byteCount: Int64(s.int(3)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(5))), stagedAt: Date(timeIntervalSince1970: s.double(6)), ownerProcessID: try Self.decodeOwner(s.int(7), token: token))
    }

    public func uploads() throws -> [AttachmentIndexUpload] {
        let s = try database.prepare("SELECT token,blob_id,filename,mime_type,byte_count,kind,created_at,staged_at,owner_process_id FROM attachment_uploads ORDER BY token", operation: "list attachment uploads")
        var result: [AttachmentIndexUpload] = []
        while try s.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: s.text(0)), let kind = AttachmentKind(rawValue: s.text(5)) else { continue }
            result.append(.init(token: token, metadata: .init(id: s.text(1), filename: s.text(2), mimeType: s.text(3), byteCount: Int64(s.int(4)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(6))), stagedAt: Date(timeIntervalSince1970: s.double(7)), ownerProcessID: try Self.decodeOwner(s.int(8), token: token)))
        }
        return result
    }

    /// Claims a staged token for exactly one account and conversation. The
    /// upload and its claim live in the same database so expiration and
    /// publication cannot observe a half-written claim.
    public func claimDraftUpload(_ upload: StagedAttachment, owner: AttachmentDraftOwner) throws {
        try database.transaction("claim attachment draft upload") {
            guard owner.isValid, let indexed = try uploadSync(token: upload.id),
                  Self.matchesStagedMetadata(indexed.metadata, upload.metadata) else {
                throw PersistenceError.corrupt(operation: "invalid attachment draft upload")
            }
            if let existing = try draftUploadSync(token: upload.id) {
                guard existing.owner == owner else { throw PersistenceError.corrupt(operation: "attachment draft owner mismatch") }
                return
            }
            let statement = try database.prepare("INSERT INTO attachment_draft_uploads(token,account_id,conversation_id) VALUES(?,?,?)", operation: "claim attachment draft upload")
            try statement.bind(upload.id.uuidString, at: 1)
            try statement.bind(owner.accountID, at: 2)
            try statement.bind(owner.conversationID.uuidString, at: 3)
            _ = try statement.step()
        }
    }

    private static func matchesStagedMetadata(_ stored: AttachmentMetadata, _ supplied: AttachmentMetadata) -> Bool {
        stored.id == supplied.id && stored.filename == supplied.filename && stored.mimeType == supplied.mimeType
            && stored.byteCount == supplied.byteCount && stored.kind == supplied.kind
            && stored.altText == supplied.altText
            // SQLite stores epoch seconds as a Double. Reconstructing a Date
            // may lose a fraction of a microsecond around the reference epoch.
            && abs(stored.createdAt.timeIntervalSince(supplied.createdAt)) < 0.000_001
    }

    public func draftUpload(token: UUID) throws -> AttachmentDraftUpload? {
        try draftUploadSync(token: token)
    }

    public func draftUploads(owner: AttachmentDraftOwner) throws -> [AttachmentDraftUpload] {
        guard owner.isValid else { throw PersistenceError.corrupt(operation: "invalid attachment draft owner") }
        let statement = try database.prepare("SELECT token FROM attachment_draft_uploads WHERE account_id=? AND conversation_id=? ORDER BY rowid", operation: "list attachment draft uploads")
        try statement.bind(owner.accountID, at: 1)
        try statement.bind(owner.conversationID.uuidString, at: 2)
        var result: [AttachmentDraftUpload] = []
        while try statement.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: statement.text(0)), let upload = try draftUploadSync(token: token) else {
                throw PersistenceError.corrupt(operation: "invalid attachment draft claim")
            }
            result.append(upload)
        }
        return result
    }

    public func allDraftUploads() throws -> [AttachmentDraftUpload] {
        let statement = try database.prepare("SELECT token FROM attachment_draft_uploads ORDER BY rowid", operation: "list all attachment draft uploads")
        var result: [AttachmentDraftUpload] = []
        while try statement.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: statement.text(0)), let upload = try draftUploadSync(token: token) else {
                throw PersistenceError.corrupt(operation: "invalid attachment draft claim")
            }
            result.append(upload)
        }
        return result
    }

    public func draftUploadTokens() throws -> Set<UUID> {
        let statement = try database.prepare("SELECT token FROM attachment_draft_uploads", operation: "list attachment draft tokens")
        var tokens = Set<UUID>()
        while try statement.step() == SQLITE_ROW {
            guard let token = UUID(uuidString: statement.text(0)) else { throw PersistenceError.corrupt(operation: "invalid attachment draft token") }
            tokens.insert(token)
        }
        return tokens
    }

    /// Write all attachment handoff markers together before the transcript is
    /// persisted. Recovery can then distinguish an unfinished send from a
    /// message that already owns the same bytes.
    public func prepareDraftSend(_ uploads: [StagedAttachment], owner: AttachmentDraftOwner, messageID: UUID) throws {
        let identity = AttachmentSendProcessIdentity.capture(pid: getpid())
        try database.transaction("prepare attachment draft send") {
            guard owner.isValid, Set(uploads.map(\.id)).count == uploads.count else {
                throw PersistenceError.corrupt(operation: "duplicate attachment draft send token")
            }
            for upload in uploads {
                guard let claim = try draftUploadSync(token: upload.id), claim.owner == owner,
                      Self.matchesStagedMetadata(claim.upload.metadata, upload.metadata),
                      claim.sendingMessageID == nil || (claim.sendingMessageID == messageID && Self.isCurrentProcess(claim, identity: identity)) else {
                    throw PersistenceError.corrupt(operation: "attachment draft send mismatch")
                }
            }
            let statement = try database.prepare("UPDATE attachment_draft_uploads SET sending_message_id=?,sending_process_id=?,sending_start_seconds=?,sending_start_microseconds=? WHERE token=?", operation: "prepare attachment draft send")
            for upload in uploads {
                try statement.bind(messageID.uuidString, at: 1); try statement.bind(Int(getpid()), at: 2)
                try statement.bindOptional(identity.map { Int($0.startSeconds) }, at: 3)
                try statement.bindOptional(identity.map { Int($0.startMicroseconds) }, at: 4)
                try statement.bind(upload.id.uuidString, at: 5); _ = try statement.step(); statement.reset()
            }
        }
    }

    public func clearDraftSend(_ uploads: [StagedAttachment], owner: AttachmentDraftOwner, messageID: UUID) throws {
        let identity = AttachmentSendProcessIdentity.capture(pid: getpid())
        try database.transaction("clear attachment draft send") {
            guard owner.isValid, Set(uploads.map(\.id)).count == uploads.count else {
                throw PersistenceError.corrupt(operation: "invalid attachment draft send owner")
            }
            for upload in uploads {
                guard let claim = try draftUploadSync(token: upload.id), claim.owner == owner,
                      claim.sendingMessageID == messageID, Self.isCurrentProcess(claim, identity: identity) else {
                    throw PersistenceError.corrupt(operation: "attachment draft send mismatch")
                }
            }
            let statement = try database.prepare("UPDATE attachment_draft_uploads SET sending_message_id=NULL,sending_process_id=NULL,sending_start_seconds=NULL,sending_start_microseconds=NULL WHERE token=?", operation: "clear attachment draft send")
            for upload in uploads { try statement.bind(upload.id.uuidString, at: 1); _ = try statement.step(); statement.reset() }
        }
    }

    /// The lifecycle verifies that the original process is gone before
    /// calling this recovery-only compare-and-clear operation.
    public func recoverDraftSend(_ expected: AttachmentDraftUpload) throws {
        try database.transaction("recover attachment draft send") {
            guard let claim = try draftUploadSync(token: expected.upload.id), claim == expected else {
                throw PersistenceError.corrupt(operation: "attachment draft recovery mismatch")
            }
            let statement = try database.prepare("UPDATE attachment_draft_uploads SET sending_message_id=NULL,sending_process_id=NULL,sending_start_seconds=NULL,sending_start_microseconds=NULL WHERE token=?", operation: "recover attachment draft send")
            try statement.bind(expected.upload.id.uuidString, at: 1); _ = try statement.step()
        }
    }

    private static func isCurrentProcess(_ claim: AttachmentDraftUpload, identity: AttachmentSendProcessIdentity?) -> Bool {
        guard claim.sendingProcessID == getpid() else { return false }
        guard let seconds = claim.sendingProcessStartSeconds, let microseconds = claim.sendingProcessStartMicroseconds else { return true }
        return identity?.startSeconds == seconds && identity?.startMicroseconds == microseconds
    }

    private func draftUploadSync(token: UUID) throws -> AttachmentDraftUpload? {
        let statement = try database.prepare("SELECT account_id,conversation_id,sending_message_id,sending_process_id,sending_start_seconds,sending_start_microseconds FROM attachment_draft_uploads WHERE token=?", operation: "load attachment draft upload")
        try statement.bind(token.uuidString, at: 1)
        guard try statement.step() == SQLITE_ROW else { return nil }
        let account = statement.text(0), message = statement.text(2), process = statement.int(3)
        let secondsText = statement.text(4), microsecondsText = statement.text(5)
        let seconds = secondsText.isEmpty ? nil : Int64(secondsText)
        let microseconds = microsecondsText.isEmpty ? nil : Int64(microsecondsText)
        guard let conversationID = UUID(uuidString: statement.text(1)),
              AttachmentDraftOwner(accountID: account, conversationID: conversationID).isValid,
              (message.isEmpty && process == 0) || (!message.isEmpty && UUID(uuidString: message) != nil && process > 0 && process <= Int(Int32.max)),
              (secondsText.isEmpty && microsecondsText.isEmpty) ||
                (!message.isEmpty && seconds != nil && seconds! > 0 && microseconds != nil && (0..<1_000_000).contains(microseconds!)),
              let indexed = try uploadSync(token: token) else {
            throw PersistenceError.corrupt(operation: "invalid attachment draft claim")
        }
        return AttachmentDraftUpload(upload: .init(id: token, metadata: indexed.metadata),
            owner: .init(accountID: account, conversationID: conversationID),
            sendingMessageID: message.isEmpty ? nil : UUID(uuidString: message),
            sendingProcessID: message.isEmpty ? nil : Int32(process),
            sendingProcessStartSeconds: seconds, sendingProcessStartMicroseconds: microseconds)
    }

    /// Removes a staged token and durably records the intent to quarantine its
    /// blob if no other upload or message still reaches it.
    @discardableResult
    public func abortUpload(token: UUID, now: Date) throws -> AttachmentMetadata? {
        try database.transaction("abort attachment upload") {
            guard try draftUploadSync(token: token) == nil else { throw PersistenceError.corrupt(operation: "attachment belongs to a draft") }
            return try abortUploadSync(token: token, now: now)
        }
    }

    public func abortDraftUpload(token: UUID, owner: AttachmentDraftOwner, now: Date) throws -> AttachmentMetadata? {
        try database.transaction("abort attachment draft upload") {
            guard owner.isValid else { throw PersistenceError.corrupt(operation: "invalid attachment draft owner") }
            guard let claim = try draftUploadSync(token: token) else { return nil }
            guard claim.owner == owner, claim.sendingMessageID == nil else {
                throw PersistenceError.corrupt(operation: "attachment draft owner mismatch")
            }
            return try abortUploadSync(token: token, now: now)
        }
    }

    private func abortUploadSync(token: UUID, now: Date) throws -> AttachmentMetadata? {
        guard let upload = try uploadSync(token: token) else { return nil }
        let statement = try database.prepare("DELETE FROM attachment_uploads WHERE token=?", operation: "abort attachment upload")
        try statement.bind(token.uuidString, at: 1); _ = try statement.step()
        if try referenceCountSync(blobID: upload.metadata.id) == 0 && uploadCountSync(blobID: upload.metadata.id) == 0 {
            try upsertBlob(upload.metadata, state: .quarantinePending, quarantineAt: now)
        }
        return upload.metadata
    }

    public func commitUpload(token: UUID, owner: AttachmentReferenceOwner, now: Date) throws -> AttachmentMetadata {
        try database.transaction("commit attachment upload") {
            guard let upload = try uploadSync(token: token) else { throw PersistenceError.corrupt(operation: "missing attachment upload") }
            if let claim = try draftUploadSync(token: token) {
                guard claim.owner.conversationID == owner.conversationID,
                      claim.sendingMessageID == owner.messageID else {
                    throw PersistenceError.corrupt(operation: "attachment draft publication mismatch")
                }
            }
            if let existing = try blobSync(id: upload.metadata.id), existing.byteCount != upload.metadata.byteCount {
                throw PersistenceError.corrupt(operation: "attachment digest has conflicting size")
            }
            try upsertBlob(upload.metadata, state: .active, quarantineAt: nil)
            try insertReference(blobID: upload.metadata.id, owner: owner, now: now)
            let remove = try database.prepare("DELETE FROM attachment_uploads WHERE token=?", operation: "finish attachment upload")
            try remove.bind(token.uuidString, at: 1); _ = try remove.step()
            return upload.metadata
        }
    }

    public func addReference(metadata: AttachmentMetadata, owner: AttachmentReferenceOwner, now: Date) throws {
        try database.transaction("add attachment reference") {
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
            let count = try referenceCountSync(blobID: blobID)
            let uploadCount = try uploadCountSync(blobID: blobID)
            if count == 0 && uploadCount == 0 {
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

    public func hasReachability(blobID: String) throws -> Bool {
        try referenceCountSync(blobID: blobID) > 0 || uploadCountSync(blobID: blobID) > 0
    }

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

    public func recordUnindexedBlob(id: String, byteCount: Int64, at date: Date) throws {
        let s = try database.prepare("INSERT INTO attachment_blobs(id,byte_count,state,quarantine_at) VALUES(?,?,'quarantined',?) ON CONFLICT(id) DO UPDATE SET byte_count=excluded.byte_count,state='quarantined',quarantine_at=excluded.quarantine_at", operation: "record unindexed attachment")
        try s.bind(id, at: 1); try s.bind(Int(byteCount), at: 2); try s.bind(date.timeIntervalSince1970, at: 3); _ = try s.step()
    }

    public func deleteBlobRecord(id: String) throws {
        let s = try database.prepare("DELETE FROM attachment_blobs WHERE id=? AND NOT EXISTS(SELECT 1 FROM attachment_references WHERE blob_id=?) AND NOT EXISTS(SELECT 1 FROM attachment_uploads WHERE blob_id=?)", operation: "delete unreachable attachment blob record")
        try s.bind(id, at: 1); try s.bind(id, at: 2); try s.bind(id, at: 3); _ = try s.step()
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
        let s = try database.prepare("SELECT blob_id,filename,mime_type,byte_count,kind,created_at,staged_at,owner_process_id FROM attachment_uploads WHERE token=?", operation: "load attachment upload")
        try s.bind(token.uuidString, at: 1)
        guard try s.step() == SQLITE_ROW, let kind = AttachmentKind(rawValue: s.text(4)) else { return nil }
        return .init(token: token, metadata: .init(id: s.text(0), filename: s.text(1), mimeType: s.text(2), byteCount: Int64(s.int(3)), kind: kind, createdAt: Date(timeIntervalSince1970: s.double(5))), stagedAt: Date(timeIntervalSince1970: s.double(6)), ownerProcessID: try Self.decodeOwner(s.int(7), token: token))
    }

    private static func decodeOwner(_ value: Int, token: UUID) throws -> Int32? {
        guard value >= 0, let pid = Int32(exactly: value) else {
            throw PersistenceError.invalidData(table: "attachment_uploads", row: token.uuidString, field: "owner_process_id")
        }
        return pid == 0 ? nil : pid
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
