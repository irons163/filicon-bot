import Foundation
import Dispatch
import Darwin
import CryptoKit
import UniformTypeIdentifiers
import FiliconDomain
import FiliconPersistence

public enum AttachmentLifecycleFaultPoint: String, Sendable {
    case beforeCommitDatabase
    case afterBlobWriteBeforeUploadIndex
    case afterUploadIndex
    case afterCommitDatabase
    case afterAbortDatabase
    case afterRemoveReferenceDatabase
    case afterQuarantineFileMove
    case afterRestoreFileMove
    case afterGarbageCollectionFileDelete
    case afterUnindexedBlobRecord
}

public struct AttachmentLifecycleConfiguration: Sendable {
    public var quarantineGracePeriod: TimeInterval
    public var stagedUploadLifetime: TimeInterval
    public var coordinationTimeout: TimeInterval
    public var quotaCheck: (@Sendable (_ usage: AttachmentStorageUsage, _ requestedBytes: Int64) throws -> Void)?

    public init(
        quarantineGracePeriod: TimeInterval = 7 * 24 * 60 * 60,
        stagedUploadLifetime: TimeInterval = 24 * 60 * 60,
        coordinationTimeout: TimeInterval = 30,
        quotaCheck: (@Sendable (AttachmentStorageUsage, Int64) throws -> Void)? = nil
    ) {
        self.quarantineGracePeriod = max(0, quarantineGracePeriod)
        self.stagedUploadLifetime = max(0, stagedUploadLifetime)
        self.coordinationTimeout = coordinationTimeout.isFinite ? min(300, max(0.1, coordinationTimeout)) : 30
        self.quotaCheck = quotaCheck
    }
}

public struct AttachmentDraftSendRecoveryReport: Equatable, Sendable {
    public var restoredDrafts = 0
    public var committedAttachments = 0
    public var waitingForLiveSends = 0
    public var missingConversations = 0
    public init() {}
}

private final class ActiveAttachmentDraftSends: @unchecked Sendable {
    private let lock = NSLock()
    private var messageIDs = Set<UUID>()

    func insert(_ id: UUID) -> Bool { lock.withLock { messageIDs.insert(id).inserted } }
    func remove(_ id: UUID) { lock.withLock { _ = messageIDs.remove(id) } }
    func contains(_ id: UUID) -> Bool { lock.withLock { messageIDs.contains(id) } }
}

/// App-facing attachment coordinator. It owns the ordering contract between
/// the content-addressed files and the SQLite reference authority.
public actor AttachmentLifecycle {
    public typealias Clock = @Sendable () -> Date
    public typealias FaultInjector = @Sendable (AttachmentLifecycleFaultPoint) throws -> Void
    private static let activeDraftSends = ActiveAttachmentDraftSends()

    // File inspection, coordination and synchronous commit hooks may block.
    // Keep this actor serial without blocking cooperative executor workers.
    private nonisolated let lifecycleExecutor = DispatchSerialQueue(label: "Filicon.AttachmentLifecycle")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { lifecycleExecutor.asUnownedSerialExecutor() }

    private let store: AttachmentStore
    private let references: AttachmentReferenceRepository
    private let configuration: AttachmentLifecycleConfiguration
    private let clock: Clock
    private let injectFault: FaultInjector
    // The actor can reenter while awaiting its file lock or storage actors.
    // Serialize locally first, then coordinate all instances using this CAS root.
    private var operationInProgress = false
    private var operationWaiters: [CheckedContinuation<Void, Never>] = []
    private var operationLockFD: Int32 = -1

    private func acquireOperation() async throws {
        if !operationInProgress {
            operationInProgress = true
        } else {
            await withCheckedContinuation { operationWaiters.append($0) }
        }
        do {
            let configuredTimeout = configuration.coordinationTimeout
            let timeout = configuredTimeout.isFinite ? min(300, max(0.1, configuredTimeout)) : 30
            operationLockFD = try await Self.acquireDirectoryLock(store.rootURL, timeout: timeout)
        } catch {
            releaseLocalOperation()
            throw error
        }
    }

    private func releaseOperation() {
        if operationLockFD >= 0 {
            flock(operationLockFD, LOCK_UN)
            Darwin.close(operationLockFD)
            operationLockFD = -1
        }
        releaseLocalOperation()
    }

    private func releaseLocalOperation() {
        if operationWaiters.isEmpty { operationInProgress = false }
        else { operationWaiters.removeFirst().resume() }
    }

    /// The lock file is permanent: unlinking it while another process holds
    /// it would create two independent locks. Wait off Swift's executor and
    /// fail closed after a bounded wait instead of hanging the UI indefinitely.
    private nonisolated static func acquireDirectoryLock(_ root: URL, timeout: TimeInterval) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                    let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard directory >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                    defer { Darwin.close(directory) }
                    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
                    var descriptor: Int32 = -1
                    while descriptor < 0 {
                        descriptor = Darwin.openat(directory, ".lifecycle.lock",
                            O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
                        if descriptor >= 0 { break }
                        let code = errno
                        guard code == ENOENT || code == EINTR else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                        guard DispatchTime.now().uptimeNanoseconds < deadline else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                        usleep(1_000)
                    }
                    var acquired = false
                    defer { if !acquired { Darwin.close(descriptor) } }
                    var info = stat()
                    guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                          info.st_nlink == 1 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL))
                    }
                    while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                        let code = errno
                        guard code == EWOULDBLOCK || code == EINTR else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                        }
                        guard DispatchTime.now().uptimeNanoseconds < deadline else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
                        }
                        usleep(50_000)
                    }
                    acquired = true
                    continuation.resume(returning: descriptor)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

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
        try await acquireOperation(); defer { releaseOperation() }
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey])
        try await checkQuota(requestedBytes: Int64(values.fileSize ?? 0))
        let metadata = try await store.ingest(fileURL: fileURL, declaredMIMEType: declaredMIMEType)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock())
        try injectFault(.afterUploadIndex)
        return upload
    }

    /// Run a storage-only snapshot while every cooperating lifecycle using
    /// this attachment root is excluded. The callback must not call back into
    /// this lifecycle, since its operations use the same non-reentrant lane.
    public func withExclusiveStorageSnapshot<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await acquireOperation(); defer { releaseOperation() }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Capture a selected file once, before quota admission, so the installed
    /// bytes cannot change when its pathname or contents are replaced.
    public func captureSelectedFile(_ fileURL: URL, declaredMIMEType: String? = nil,
                                    maximumBytes: Int64) throws -> (file: PreparedAgentPublicationFile, mimeType: String) {
        guard fileURL.isFileURL, maximumBytes >= 0, maximumBytes < Int64(Int.max) else {
            throw AttachmentStoreError.notRegularFile
        }
        let mimeType = declaredMIMEType ?? UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        let formatLimit = AttachmentLimits.byteLimit(filename: fileURL.lastPathComponent, mimeType: mimeType)
        let limit = min(maximumBytes, formatLimit)
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let descriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AttachmentStoreError.notRegularFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw AttachmentStoreError.notRegularFile
        }
        guard info.st_size <= limit else {
            if formatLimit <= maximumBytes { throw AttachmentStoreError.tooLarge(filename: fileURL.lastPathComponent, limitBytes: formatLimit) }
            throw StorageQuotaError.recordTooLarge(limit: maximumBytes, requested: info.st_size)
        }
        var bytes = Data()
        while true {
            try Task.checkCancellation()
            let remaining = Int(limit) + 1 - bytes.count
            let chunk = try handle.read(upToCount: min(256 * 1_024, remaining)) ?? Data()
            if chunk.isEmpty { break }
            bytes.append(chunk)
            guard Int64(bytes.count) <= limit else {
                if formatLimit <= maximumBytes { throw AttachmentStoreError.tooLarge(filename: fileURL.lastPathComponent, limitBytes: formatLimit) }
                throw StorageQuotaError.recordTooLarge(limit: maximumBytes, requested: Int64(bytes.count))
            }
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, after.st_dev == info.st_dev, after.st_ino == info.st_ino,
              after.st_size == info.st_size, Int64(bytes.count) == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else {
            throw AttachmentStoreError.corrupt("source-changed")
        }
        let file = try PreparedAgentPublicationFile(bytes: bytes, filename: fileURL.lastPathComponent, declaredMIMEType: mimeType)
        return (file, mimeType)
    }

    public func stage(data: Data, filename: String, declaredMIMEType: String,
                      preservingFilename: Bool = false) async throws -> StagedAttachment {
        try await acquireOperation(); defer { releaseOperation() }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try await checkQuotaForStaging(id: digest, requestedBytes: Int64(data.count))
        let metadata = try await store.ingestForLifecycle(data: data, filename: filename, declaredMIMEType: declaredMIMEType,
            preservingFilename: preservingFilename)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock())
        try injectFault(.afterUploadIndex)
        return upload
    }

    /// Stages only the captured reviewed bytes; never reopens a source URL.
    /// App-level quota reservation must encompass this operation as well.
    public func stage(prepared: PreparedAgentPublicationFile, verifiedImageMIMEType: String? = nil) async throws -> StagedAttachment {
        try await acquireOperation(); defer { releaseOperation() }
        try Task.checkCancellation()
        try await checkQuotaForStaging(id: prepared.digest, requestedBytes: Int64(prepared.bytes.count))
        try Task.checkCancellation()
        let metadata = try await store.ingestForLifecycle(prepared: prepared, createdAt: clock(),
            verifiedImageMIMEType: verifiedImageMIMEType)
        try injectFault(.afterBlobWriteBeforeUploadIndex)
        let upload = StagedAttachment(id: UUID(), metadata: metadata)
        try await references.registerUpload(upload, stagedAt: clock())
        try injectFault(.afterUploadIndex)
        return upload
    }

    /// DB-first makes a committed message durable even if restoring a file is
    /// interrupted; startup reconciliation can replay the restore.
    public func commit(_ upload: StagedAttachment, to owner: AttachmentReferenceOwner) async throws -> AttachmentMetadata {
        try await acquireOperation(); defer { releaseOperation() }
        guard let indexed = try await references.upload(token: upload.id) else {
            throw PersistenceError.corrupt(operation: "missing attachment upload")
        }
        try await validateRestorableBlob(indexed.metadata)
        try injectFault(.beforeCommitDatabase)
        let metadata = try await references.commitUpload(token: upload.id, owner: owner, now: clock())
        try injectFault(.afterCommitDatabase)
        try await store.restore(id: metadata.id)
        try injectFault(.afterRestoreFileMove)
        return metadata
    }

    public func claimDraft(_ upload: StagedAttachment, owner: AttachmentDraftOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        try Task.checkCancellation()
        try await references.claimDraftUpload(upload, owner: owner)
    }

    public func draftUploads(owner: AttachmentDraftOwner) async throws -> [AttachmentDraftUpload] {
        try await acquireOperation(); defer { releaseOperation() }
        return try await references.draftUploads(owner: owner)
    }

    public func validateDraftUpload(_ upload: StagedAttachment, owner: AttachmentDraftOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        guard let claim = try await references.draftUpload(token: upload.id), claim.owner == owner,
              claim.sendingMessageID == nil else { throw AttachmentStoreError.missing(upload.metadata.id) }
        try await store.validateDraftBlob(for: claim.upload.metadata)
    }

    public func prepareDraftSend(_ uploads: [StagedAttachment], owner: AttachmentDraftOwner, messageID: UUID) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        try Task.checkCancellation()
        guard !uploads.isEmpty else { return }
        // Check every authoritative claim before recording any send marker.
        // The repository performs its own atomic owner/metadata checks below.
        for upload in uploads {
            guard let claim = try await references.draftUpload(token: upload.id), claim.owner == owner else {
                throw PersistenceError.corrupt(operation: "attachment draft send mismatch")
            }
            try await validateRestorableBlob(claim.upload.metadata)
        }
        let inserted = Self.activeDraftSends.insert(messageID)
        do { try await references.prepareDraftSend(uploads, owner: owner, messageID: messageID) }
        catch {
            if inserted { Self.activeDraftSends.remove(messageID) }
            throw error
        }
    }

    /// The send owner calls this after all of its foreground work ends. A
    /// remaining marker can then be reconciled even while this app stays open.
    public nonisolated static func finishDraftSend(messageID: UUID) {
        activeDraftSends.remove(messageID)
    }

    public func clearDraftSend(_ uploads: [StagedAttachment], owner: AttachmentDraftOwner, messageID: UUID) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        try await references.clearDraftSend(uploads, owner: owner, messageID: messageID)
    }

    public func preserveReferenceAsDraft(_ metadata: AttachmentMetadata, messageOwner: AttachmentReferenceOwner,
                                         draftOwner: AttachmentDraftOwner) async throws -> StagedAttachment? {
        try await acquireOperation(); defer { releaseOperation() }
        guard try await references.isReferenced(blobID: metadata.id, owner: messageOwner) else { return nil }
        try await store.restore(id: metadata.id)
        try await store.validateDraftBlob(for: metadata)
        let inserted = Self.activeDraftSends.insert(messageOwner.messageID)
        do {
            return try await references.cloneReferenceAsDraft(metadata, messageOwner: messageOwner,
                draftOwner: draftOwner, now: clock())
        } catch {
            if inserted { Self.activeDraftSends.remove(messageOwner.messageID) }
            throw error
        }
    }

    /// Reconcile handoffs left by a process that exited. Load each durable
    /// conversation only after checking the process, so a snapshot captured
    /// while the sender was alive cannot miss its last committed message.
    /// The loader must not call back into this lifecycle's operation lane.
    /// A supplied owner limits recovery to that account and conversation.
    /// Individual corrupt or missing blobs and mismatched transcripts remain
    /// pending while unrelated claims are recovered; the first such error is
    /// thrown after the pass. Storage-wide and cancellation errors stop it.
    public func recoverDraftSends(
        owner: AttachmentDraftOwner? = nil,
        loadConversation: @Sendable (UUID) async throws -> Conversation?
    ) async throws -> AttachmentDraftSendRecoveryReport {
        try await acquireOperation(); defer { releaseOperation() }
        var report = AttachmentDraftSendRecoveryReport()
        var firstIntegrityError: (any Error)?
        let claims: [AttachmentDraftUpload]
        if let owner { claims = try await references.draftUploads(owner: owner) }
        else { claims = try await references.allDraftUploads() }
        for claim in claims {
            guard let messageID = claim.sendingMessageID, let processID = claim.sendingProcessID else { continue }
            let live: Bool
            if let seconds = claim.sendingProcessStartSeconds, let microseconds = claim.sendingProcessStartMicroseconds {
                live = AttachmentSendProcessIdentity(pid: processID, startSeconds: seconds,
                    startMicroseconds: microseconds).isAliveOrIndeterminate
            } else { live = Self.isLiveProcess(processID) }
            let currentIdentity = AttachmentSendProcessIdentity.capture(pid: getpid())
            let belongsToCurrentProcess = processID == getpid() && (
                claim.sendingProcessStartSeconds == nil ||
                    (claim.sendingProcessStartSeconds == currentIdentity?.startSeconds &&
                     claim.sendingProcessStartMicroseconds == currentIdentity?.startMicroseconds)
            )
            if live && (!belongsToCurrentProcess || Self.activeDraftSends.contains(messageID)) {
                report.waitingForLiveSends += 1
                continue
            }
            guard let conversation = try await loadConversation(claim.owner.conversationID) else {
                // Do not destroy a claim merely because its conversation is
                // unavailable in the supplied snapshot.
                report.missingConversations += 1
                continue
            }
            if let message = conversation.messages.first(where: { $0.id == messageID }) {
                let source = claim.upload.metadata
                guard message.role == .user, message.attachments.contains(where: {
                    $0.id == source.id && $0.filename == source.filename && $0.mimeType == source.mimeType
                        && $0.byteCount == source.byteCount && $0.kind == source.kind && $0.hasValidAltText
                }) else {
                    if firstIntegrityError == nil {
                        firstIntegrityError = PersistenceError.corrupt(operation: "attachment draft send transcript mismatch")
                    }
                    continue
                }
                do { try await validateRestorableBlob(source) }
                catch let error as AttachmentStoreError {
                    if firstIntegrityError == nil { firstIntegrityError = error }
                    continue
                }
                try injectFault(.beforeCommitDatabase)
                let metadata = try await references.commitUpload(token: claim.upload.id,
                    owner: .init(conversationID: conversation.id, messageID: messageID), now: clock())
                try injectFault(.afterCommitDatabase)
                try await store.restore(id: metadata.id)
                try injectFault(.afterRestoreFileMove)
                report.committedAttachments += 1
            } else {
                try await references.recoverDraftSend(claim)
                report.restoredDrafts += 1
            }
        }
        if let firstIntegrityError { throw firstIntegrityError }
        return report
    }

    private nonisolated static func isLiveProcess(_ pid: Int32) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    public func abortDraft(_ upload: StagedAttachment, owner: AttachmentDraftOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        guard let claim = try await references.draftUpload(token: upload.id) else { return }
        guard claim.owner == owner else {
            throw PersistenceError.corrupt(operation: "attachment draft owner mismatch")
        }
        guard let metadata = try await references.abortDraftUpload(token: upload.id, owner: owner, now: clock()) else { return }
        try injectFault(.afterAbortDatabase)
        _ = try await finishPendingQuarantineIfUnreachable(id: metadata.id)
    }

    public func abort(_ upload: StagedAttachment) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        guard let metadata = try await references.abortUpload(token: upload.id, now: clock()) else { return }
        try injectFault(.afterAbortDatabase)
        _ = try await finishPendingQuarantineIfUnreachable(id: metadata.id)
    }

    /// Adds reachability for imported/received transcript metadata after
    /// verifying that matching CAS bytes actually exist.
    public func addReference(_ metadata: AttachmentMetadata, owner: AttachmentReferenceOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        try await validateRestorableBlob(metadata)
        try injectFault(.beforeCommitDatabase)
        try await references.addReference(metadata: metadata, owner: owner, now: clock())
        try injectFault(.afterCommitDatabase)
        try await store.restore(id: metadata.id)
        try injectFault(.afterRestoreFileMove)
    }

    /// Must be called with the lifecycle operation lock held. The store's
    /// restore operation prefers the active copy when both copies exist.
    private func validateRestorableBlob(_ metadata: AttachmentMetadata) async throws {
        let hasActive = try await store.containsActive(id: metadata.id)
        let hasQuarantined = try await store.containsQuarantined(id: metadata.id)
        guard hasActive || hasQuarantined else {
            throw AttachmentStoreError.missing(metadata.id)
        }
        try await store.validateExistingBlob(for: metadata, quarantined: !hasActive)
    }

    /// Copies already admitted bytes into the transcript store and indexes the
    /// original metadata without exposing an unindexed file to maintenance in
    /// this lifecycle. The caller retains responsibility for admission/quota.
    public func addReference(_ metadata: AttachmentMetadata, data: Data, owner: AttachmentReferenceOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard metadata.byteCount == Int64(data.count), metadata.id == digest else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        let installed = try await store.ingestForLifecycle(data: data, filename: metadata.filename,
            declaredMIMEType: metadata.mimeType)
        guard installed.id == metadata.id, installed.byteCount == metadata.byteCount else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        try await references.addReference(metadata: metadata, owner: owner, now: clock())
        try injectFault(.afterCommitDatabase)
        try await store.restore(id: metadata.id)
        try injectFault(.afterRestoreFileMove)
    }

    public func removeReference(blobID: String, owner: AttachmentReferenceOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        let becameUnreachable = try await references.removeReference(blobID: blobID, owner: owner, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        if becameUnreachable { try await finishQuarantine(id: blobID) }
    }

    public func removeReferences(owner: AttachmentReferenceOwner) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        let ids = try await references.removeReferences(owner: owner, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        for id in ids { try await finishQuarantine(id: id) }
    }

    public func removeReferences(conversationID: UUID) async throws {
        try await acquireOperation(); defer { releaseOperation() }
        let ids = try await references.removeReferences(conversationID: conversationID, now: clock())
        try injectFault(.afterRemoveReferenceDatabase)
        for id in ids { try await finishQuarantine(id: id) }
    }

    public func data(for metadata: AttachmentMetadata, owner: AttachmentReferenceOwner) async throws -> Data {
        try await acquireOperation(); defer { releaseOperation() }
        guard try await references.isReferenced(blobID: metadata.id, owner: owner) else {
            throw AttachmentStoreError.missing(metadata.id)
        }
        return try await store.data(for: metadata)
    }

    public func usage() async throws -> AttachmentStorageUsage {
        try await acquireOperation(); defer { releaseOperation() }
        return try await references.usage()
    }

    /// Replays every cross-resource transition and adopts unindexed CAS files
    /// into quarantine. Safe to run repeatedly at every startup.
    public func reconcile() async throws -> AttachmentReconciliationReport {
        try await acquireOperation(); defer { releaseOperation() }
        let now = clock()
        var report = AttachmentReconciliationReport()
        var inventory = try await store.inventory()

        for temporary in inventory.temporaryFiles {
            try await store.removeTemporaryFile(temporary)
            report.removedTemporaryFiles += 1
        }

        let draftTokens = try await references.draftUploadTokens()
        for upload in try await references.uploads()
        where upload.stagedAt <= now.addingTimeInterval(-configuration.stagedUploadLifetime)
            && !draftTokens.contains(upload.token) && !Self.hasLiveUploadOwner(upload) {
            if let metadata = try await references.abortUpload(token: upload.token, now: now),
               try await finishPendingQuarantineIfUnreachable(id: metadata.id) {
                report.repairedTransitions += 1
            }
        }

        let stagedIDs = Set(try await references.uploads().map { $0.metadata.id })
        let indexed = try await references.blobs()
        let indexedIDs = Set(indexed.map(\.id))
        let unindexedIDs = Set(inventory.active.keys).union(inventory.quarantined.keys)
            .subtracting(indexedIDs).subtracting(stagedIDs)
        for id in unindexedIDs.sorted() {
            let byteCount = inventory.active[id] ?? inventory.quarantined[id] ?? 0
            try await references.recordUnindexedBlob(id: id, byteCount: byteCount, at: now)
            try injectFault(.afterUnindexedBlobRecord)
            if inventory.active[id] != nil { try await store.quarantine(id: id) }
            try await references.markQuarantined(id: id, at: now)
            report.quarantinedUnindexedBlobs += 1
        }

        inventory = try await store.inventory()
        for blob in try await references.blobs() {
            let hasActive = inventory.active[blob.id] != nil
            let hasQuarantine = inventory.quarantined[blob.id] != nil
            if !hasActive && !hasQuarantine {
                if !stagedIDs.contains(blob.id), try await references.referenceCount(blobID: blob.id) == 0 {
                    try await references.deleteBlobRecord(id: blob.id)
                    report.removedMissingRecords += 1
                }
                continue
            }
            let referenceCount = try await references.referenceCount(blobID: blob.id)
            let reachable = stagedIDs.contains(blob.id) || referenceCount > 0
            if reachable || blob.state == .active {
                if hasQuarantine || !hasActive {
                    try await store.restore(id: blob.id)
                    try await references.markActive(id: blob.id)
                    report.repairedTransitions += 1
                }
            } else if hasActive || blob.state == .quarantinePending {
                try await store.quarantine(id: blob.id)
                try await references.markQuarantined(id: blob.id, at: blob.quarantineAt ?? now)
                report.repairedTransitions += 1
            }
        }
        return report
    }

    private nonisolated static func hasLiveUploadOwner(_ upload: AttachmentIndexUpload) -> Bool {
        guard let pid = upload.ownerProcessID else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    public func collectGarbage() async throws -> AttachmentGarbageCollectionReport {
        try await acquireOperation(); defer { releaseOperation() }
        let now = clock()
        let cutoff = now.addingTimeInterval(-configuration.quarantineGracePeriod)
        var quarantined = 0
        var restored = 0
        var deleted = 0
        let stagedIDs = Set(try await references.uploads().map { $0.metadata.id })
        for blob in try await references.blobs() {
            let referenceCount = try await references.referenceCount(blobID: blob.id)
            let reachable = stagedIDs.contains(blob.id) || referenceCount > 0
            if reachable {
                if blob.state != .active {
                    try await store.restore(id: blob.id)
                    try injectFault(.afterRestoreFileMove)
                    try await references.markActive(id: blob.id)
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
                try await store.deleteQuarantined(id: blob.id)
                try injectFault(.afterGarbageCollectionFileDelete)
                try await references.deleteBlobRecord(id: blob.id)
                deleted += 1
            }
        }
        return .init(quarantined: quarantined, restored: restored, deleted: deleted)
    }

    private func finishQuarantine(id: String) async throws {
        do { try await store.quarantine(id: id) }
        catch AttachmentStoreError.missing { /* reconciliation will clean the stale index */ }
        try injectFault(.afterQuarantineFileMove)
        try await references.markQuarantined(id: id, at: clock())
    }

    private func finishPendingQuarantineIfUnreachable(id: String) async throws -> Bool {
        guard try await references.blob(id: id)?.state == .quarantinePending,
              try await !references.hasReachability(blobID: id) else { return false }
        try await finishQuarantine(id: id)
        return true
    }

    private func checkQuota(requestedBytes: Int64) async throws {
        if let check = configuration.quotaCheck {
            try check(try await references.usage(), max(0, requestedBytes))
        }
    }

    private func checkQuotaForStaging(id: String, requestedBytes: Int64) async throws {
        // The existing, indexed quarantine file is verified against these
        // bytes by ingest before it can be restored. It already contributes to
        // lifecycle usage and does not consume a second copy's worth of space.
        let indexed = try await references.blob(id: id)
        let reusing: Bool
        if indexed?.byteCount == requestedBytes { reusing = try await store.containsQuarantined(id: id) }
        else { reusing = false }
        try await checkQuota(requestedBytes: reusing ? 0 : requestedBytes)
    }
}
