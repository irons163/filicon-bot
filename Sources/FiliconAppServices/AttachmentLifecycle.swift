import Foundation
import FiliconDomain
import FiliconPersistence

public enum AttachmentLifecycleFaultPoint: String, Sendable {
    case afterBlobWriteBeforeUploadIndex
    case afterUploadIndex
    case afterCommitDatabase
    case afterAbortDatabase
    case afterRemoveReferenceDatabase
    case afterQuarantineFileMove
    case afterRestoreFileMove
    case beforeGarbageCollectionFileDelete
    case afterGarbageCollectionValidation
    case afterReferenceFileCheck
    case afterGarbageCollectionFileDelete
    case afterUnindexedBlobRecord
    case beforeMissingBlobRetirement
    case afterMissingBlobValidation
}

public struct AttachmentLifecycleConfiguration: Sendable {
    public var quarantineGracePeriod: TimeInterval
    public var stagedUploadLifetime: TimeInterval
    public var quotaCheck: (@Sendable (_ usage: AttachmentStorageUsage, _ requestedBytes: Int64) throws -> Void)?

    public init(
        quarantineGracePeriod: TimeInterval = 7 * 24 * 60 * 60,
        stagedUploadLifetime: TimeInterval = 24 * 60 * 60,
        quotaCheck: (@Sendable (AttachmentStorageUsage, Int64) throws -> Void)? = nil
    ) {
        self.quarantineGracePeriod = max(0, quarantineGracePeriod)
        self.stagedUploadLifetime = max(0, stagedUploadLifetime)
        self.quotaCheck = quotaCheck
    }
}

/// App-facing attachment coordinator. It owns the ordering contract between
/// the content-addressed files and the SQLite reference authority.
public actor AttachmentLifecycle {
    public typealias Clock = @Sendable () -> Date
    public typealias FaultInjector = @Sendable (AttachmentLifecycleFaultPoint) throws -> Void

    private let store: AttachmentStore
    private let references: AttachmentReferenceRepository
    private let configuration: AttachmentLifecycleConfiguration
    private let clock: Clock
    private let injectFault: FaultInjector

    public init(
        store: AttachmentStore,
        references: AttachmentReferenceRepository,
        configuration: AttachmentLifecycleConfiguration = .init(),
        clock: @escaping Clock = Date.init,
        faultInjector: @escaping FaultInjector = { _ in }
    ) {
        self.store = store
        self.references = references
        self.configuration = configuration
        self.clock = clock
        self.injectFault = faultInjector
    }

    /// Convenience construction point for AppModel integration. The app can
    /// retain one lifecycle, call `reconcile()` during startup, and route all
    /// transcript attachment mutations through the methods below.
    public static func live(
        applicationSupportDirectory: URL? = nil,
        configuration: AttachmentLifecycleConfiguration = .init(),
        clock: @escaping Clock = Date.init,
        faultInjector: @escaping FaultInjector = { _ in }
    ) throws -> AttachmentLifecycle {
        let base = applicationSupportDirectory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "Filicon", directoryHint: .isDirectory)
        return try AttachmentLifecycle(
            store: AttachmentStore(rootURL: base.appending(path: "attachments", directoryHint: .isDirectory)),
            references: AttachmentReferenceRepository(databaseURL: base.appending(path: "attachment-index.sqlite")),
            configuration: configuration,
            clock: clock,
            faultInjector: faultInjector
        )
    }

    public func stage(fileURL: URL, declaredMIMEType: String? = nil) async throws -> StagedAttachment {
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        try await checkQuota(requestedBytes: Int64(values.fileSize ?? 0))
        let metadata = try await store.ingest(fileURL: fileURL, declaredMIMEType: declaredMIMEType)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock(), validateBytes: store.byteValidation(for: metadata))
        try injectFault(.afterUploadIndex)
        return upload
    }

    public func stage(data: Data, filename: String, declaredMIMEType: String) async throws -> StagedAttachment {
        try await checkQuota(requestedBytes: Int64(data.count))
        let metadata = try await store.ingest(data: data, filename: filename, declaredMIMEType: declaredMIMEType)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock(), validateBytes: store.byteValidation(for: metadata))
        try injectFault(.afterUploadIndex)
        return upload
    }

    /// Stages only the captured reviewed bytes; never reopens a source URL.
    /// App-level quota reservation must encompass this operation as well.
    public func stage(prepared: PreparedAgentPublicationFile, verifiedImageMIMEType: String? = nil) async throws -> StagedAttachment {
        try Task.checkCancellation()
        try await checkQuota(requestedBytes: Int64(prepared.bytes.count))
        try Task.checkCancellation()
        let metadata = try await store.ingest(prepared: prepared, createdAt: clock(), verifiedImageMIMEType: verifiedImageMIMEType)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock(), validateBytes: store.byteValidation(for: metadata))
        try injectFault(.afterUploadIndex)
        return upload
    }

    /// DB-first makes a committed message durable even if restoring a file is
    /// interrupted; startup reconciliation can replay the restore.
    public func commit(_ upload: StagedAttachment, to owner: AttachmentReferenceOwner) async throws -> AttachmentMetadata {
        let metadata = try await references.commitUpload(token: upload.id, owner: owner, now: clock(),
            validateBytes: { [store] metadata in try store.byteValidation(for: metadata)() })
        try injectFault(.afterCommitDatabase)
        try await store.restore(id: metadata.id)
        try injectFault(.afterRestoreFileMove)
        if try await !references.markActiveIfReachable(id: metadata.id) {
            try await finishQuarantine(id: metadata.id)
        }
        return metadata
    }

    public func abort(_ upload: StagedAttachment) async throws {
        guard let metadata = try await references.abortUpload(token: upload.id, now: clock()) else { return }
        try injectFault(.afterAbortDatabase)
        if try await references.blob(id: metadata.id)?.state == .quarantinePending {
            try await finishQuarantine(id: metadata.id)
        }
    }

    public func pinDirectThreadDraftUpload(_ upload: StagedAttachment, scope: DirectThreadDraftAttachmentScope,
                                           commit: ConversationCommitGuard = { try $0() }) async throws -> Bool {
        try await references.pinDirectThreadDraftUpload(upload, scope: scope,
            validateBytes: store.byteValidation(for: upload.metadata), commit: commit)
    }

    public func directThreadDraftUploads(scope: DirectThreadDraftAttachmentScope) async throws -> [StagedAttachment] {
        let values = try await references.directThreadDraftUploads(scope: scope)
        for value in values {
            try Task.checkCancellation()
            try store.byteValidation(for: value.upload.metadata)()
        }
        return values.map(\.upload)
    }

    public func hasDirectThreadDraftUpload(_ upload: StagedAttachment, scope: DirectThreadDraftAttachmentScope) async throws -> Bool {
        try await references.directThreadDraftUploads(scope: scope, includingPending: true).contains { $0.upload.id == upload.id }
    }

    public func pendingDirectThreadDraftUploads() async throws -> [DirectThreadDraftAttachment] {
        try await references.pendingDirectThreadDraftUploads()
    }

    public func allDirectThreadDraftUploads() async throws -> [DirectThreadDraftAttachment] {
        try await references.allDirectThreadDraftUploads()
    }

    public func reserveDirectThreadDraftSend(scope: DirectThreadDraftAttachmentScope, uploads: [StagedAttachment], messageID: UUID,
                                             commit: ConversationCommitGuard = { try $0() }) async throws {
        let tokens = Set(uploads.map(\.id))
        guard tokens.count == uploads.count else { throw CancellationError() }
        try await references.reserveDirectThreadDraftSend(scope: scope, tokens: tokens, messageID: messageID, commit: commit)
    }

    public func resetDirectThreadDraftSend(scope: DirectThreadDraftAttachmentScope, uploads: [StagedAttachment], messageID: UUID) async throws {
        try await references.resetDirectThreadDraftSend(scope: scope, tokens: Set(uploads.map(\.id)), messageID: messageID)
    }

    public func discardDirectThreadDrafts(conversationID: UUID, rootID: UUID? = nil) async throws {
        for upload in try await references.directThreadDraftUploads(conversationID: conversationID, rootID: rootID) {
            try await abort(upload)
        }
    }

    /// Adds reachability for imported/received transcript metadata after
    /// verifying that matching CAS bytes actually exist.
    public func addReference(_ metadata: AttachmentMetadata, owner: AttachmentReferenceOwner) async throws {
        let hasActive = try await store.containsActive(id: metadata.id)
        let hasQuarantined = try await store.containsQuarantined(id: metadata.id)
        guard hasActive || hasQuarantined else {
            throw AttachmentStoreError.missing(metadata.id)
        }
        try injectFault(.afterReferenceFileCheck)
        try await references.addReference(metadata: metadata, owner: owner, now: clock(), validateBytes: store.byteValidation(for: metadata))
        try injectFault(.afterCommitDatabase)
        try await store.restore(id: metadata.id)
        try injectFault(.afterRestoreFileMove)
        if try await !references.markActiveIfReachable(id: metadata.id) {
            try await finishQuarantine(id: metadata.id)
        }
    }

    public func removeReference(blobID: String, owner: AttachmentReferenceOwner) async throws {
        let becameUnreachable = try await references.removeReference(blobID: blobID, owner: owner, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        if becameUnreachable { try await finishQuarantine(id: blobID) }
    }

    public func removeReferences(owner: AttachmentReferenceOwner) async throws {
        let ids = try await references.removeReferences(owner: owner, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        for id in ids { try await finishQuarantine(id: id) }
    }

    public func removeReferences(conversationID: UUID) async throws {
        let ids = try await references.removeReferences(conversationID: conversationID, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        for id in ids { try await finishQuarantine(id: id) }
    }

    public func data(for metadata: AttachmentMetadata, owner: AttachmentReferenceOwner) async throws -> Data {
        guard try await references.isReferenced(blobID: metadata.id, owner: owner) else {
            throw AttachmentStoreError.missing(metadata.id)
        }
        return try await store.data(for: metadata)
    }

    /// Replay indexed removals without adopting or quarantining other files.
    public func finishPendingRemovals() async throws {
        for blob in try await references.blobs() where blob.state == .quarantinePending {
            try await finishQuarantine(id: blob.id)
        }
    }

    public func usage() async throws -> AttachmentStorageUsage { try await references.usage() }

    public func beginGroupDocumentInput(owner: AttachmentReferenceOwner, documents: [AttachmentMetadata]) async throws -> PendingGroupDocumentInput {
        let input = PendingGroupDocumentInput(owner: owner, blobIDs: documents.map(\.id))
        try await references.beginGroupDocumentInput(input)
        return input
    }

    public func pendingGroupDocumentInputs() async throws -> [PendingGroupDocumentInput] {
        try await references.pendingGroupDocumentInputs()
    }

    public func finishGroupDocumentInput(_ input: PendingGroupDocumentInput) async throws {
        try await references.finishGroupDocumentInput(input)
    }

    /// Replays every cross-resource transition and adopts unindexed CAS files
    /// into quarantine. Safe to run repeatedly at every startup.
    public func reconcile() async throws -> AttachmentReconciliationReport {
        let now = clock()
        var report = AttachmentReconciliationReport()
        var inventory = try await store.inventory()

        for temporary in inventory.temporaryFiles {
            if try await store.removeTemporaryFile(temporary) { report.removedTemporaryFiles += 1 }
        }

        for upload in try await references.uploads()
        where upload.stagedAt <= now.addingTimeInterval(-configuration.stagedUploadLifetime) {
            if let metadata = try await references.abortExpiredUnpinnedUpload(token: upload.token,
                stagedBefore: now.addingTimeInterval(-configuration.stagedUploadLifetime), now: now),
               try await references.blob(id: metadata.id)?.state == .quarantinePending {
                try await finishQuarantine(id: metadata.id)
                report.repairedTransitions += 1
            }
        }

        let indexed = try await references.blobs()
        let indexedIDs = Set(indexed.map(\.id))
        let unindexedIDs = Set(inventory.active.keys).union(inventory.quarantined.keys).subtracting(indexedIDs)
        for id in unindexedIDs.sorted() {
            let byteCount = inventory.active[id] ?? inventory.quarantined[id] ?? 0
            guard try await references.recordUnindexedBlob(id: id, byteCount: byteCount, at: now) else { continue }
            try injectFault(.afterUnindexedBlobRecord)
            try await finishQuarantine(id: id)
            report.quarantinedUnindexedBlobs += 1
        }

        inventory = try await store.inventory()
        for blob in try await references.blobs() {
            let hasActive = inventory.active[blob.id] != nil
            let hasQuarantine = inventory.quarantined[blob.id] != nil
            if !hasActive && !hasQuarantine {
                if try await references.referenceCount(blobID: blob.id) == 0 {
                    try injectFault(.beforeMissingBlobRetirement)
                    let isMissing = store.absenceCheck(id: blob.id), inject = injectFault
                    if try await references.retireMissingBlob(blob, isMissing: {
                        guard try isMissing() else { return false }
                        try inject(.afterMissingBlobValidation)
                        return true
                    }) { report.removedMissingRecords += 1 }
                }
                continue
            }
            let reachable = try await references.referenceCount(blobID: blob.id) > 0
            if reachable || blob.state == .active {
                if hasQuarantine || !hasActive {
                    try await store.restore(id: blob.id)
                    try injectFault(.afterRestoreFileMove)
                    if try await !references.markActiveIfReachable(id: blob.id) {
                        try await finishQuarantine(id: blob.id)
                    }
                    report.repairedTransitions += 1
                }
            } else if hasActive || blob.state == .quarantinePending {
                try await finishQuarantine(id: blob.id, quarantineAt: blob.quarantineAt ?? now)
                report.repairedTransitions += 1
            }
        }
        return report
    }

    public func collectGarbage() async throws -> AttachmentGarbageCollectionReport {
        let now = clock()
        let cutoff = now.addingTimeInterval(-configuration.quarantineGracePeriod)
        var quarantined = 0
        var restored = 0
        var deleted = 0
        for blob in try await references.blobs() {
            let reachable = try await references.referenceCount(blobID: blob.id) > 0
            if reachable {
                if blob.state != .active {
                    try await store.restore(id: blob.id)
                    try injectFault(.afterRestoreFileMove)
                    if try await !references.markActiveIfReachable(id: blob.id) {
                        try await finishQuarantine(id: blob.id)
                    }
                    restored += 1
                }
                continue
            }
            if blob.state == .quarantinePending {
                try await finishQuarantine(id: blob.id)
                quarantined += 1
                continue
            }
            if blob.state == .quarantined, let date = blob.quarantineAt, date <= cutoff {
                try injectFault(.beforeGarbageCollectionFileDelete)
                let deleteFile = store.quarantineDeletion(id: blob.id), inject = injectFault
                let retired = try await references.collectQuarantinedBlob(id: blob.id, quarantinedAt: date, deleteFile: {
                    try inject(.afterGarbageCollectionValidation)
                    try deleteFile()
                    try inject(.afterGarbageCollectionFileDelete)
                })
                if retired { deleted += 1 }
            }
        }
        return .init(quarantined: quarantined, restored: restored, deleted: deleted)
    }

    private func finishQuarantine(id: String, quarantineAt: Date? = nil) async throws {
        while true {
            do { try await store.quarantine(id: id) }
            catch AttachmentStoreError.missing { /* reconciliation will clean the stale index */ }
            try injectFault(.afterQuarantineFileMove)
            if try await references.markQuarantinedIfUnreachable(id: id, at: quarantineAt ?? clock()) { return }
            // A concurrent collector may already have retired the index row.
            // Leave its unindexed bytes quarantined for reconciliation.
            guard try await references.blob(id: id) != nil else { return }
            // A new committed reference or upload can arrive during the file
            // hop. Its last owner can also disappear during the restore;
            // only publish active while SQL still proves reachability.
            try await store.restore(id: id)
            try injectFault(.afterRestoreFileMove)
            if try await references.markActiveIfReachable(id: id) { return }
        }
    }

    private func checkQuota(requestedBytes: Int64) async throws {
        if let check = configuration.quotaCheck {
            try check(try await references.usage(), max(0, requestedBytes))
        }
    }
}
