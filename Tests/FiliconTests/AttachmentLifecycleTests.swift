import CryptoKit
import CSQLite
import Darwin
import Foundation
import Testing
import FiliconAppServices
import FiliconDomain
import FiliconPersistence

private enum InjectedAttachmentFailure: Error { case crash }

private final class AttachmentTransitionGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let maintenanceFinished = DispatchSemaphore(value: 0)
}

private func waitForAttachmentSignal(_ signal: DispatchSemaphore, seconds: Double) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: signal.wait(timeout: .now() + seconds) == .success)
        }
    }
}

private func waitForAttachmentOwnerExit(_ pid: Int32) async -> Bool {
    for _ in 0..<500 {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
    }
    return false
}

@Suite("Attachment lifecycle and reference index")
struct AttachmentLifecycleTests {
    private func setUploadOwner(at sandbox: URL, token: UUID, pid: Int32) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(sandbox.appending(path: "attachments.sqlite").path, &handle) == SQLITE_OK,
              let handle else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        let statement = "UPDATE attachment_uploads SET owner_process_id=\(pid) WHERE token='\(token.uuidString)'"
        guard sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK, sqlite3_changes(handle) == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func setDraftSendProcess(at sandbox: URL, token: UUID, pid: Int32) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(sandbox.appending(path: "attachments.sqlite").path, &handle) == SQLITE_OK,
              let handle else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        let statement = "UPDATE attachment_draft_uploads SET sending_process_id=\(pid) WHERE token='\(token.uuidString)'"
        guard sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK, sqlite3_changes(handle) == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func ageDraftSendIdentity(at sandbox: URL, token: UUID) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(sandbox.appending(path: "attachments.sqlite").path, &handle) == SQLITE_OK,
              let handle else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        let statement = "UPDATE attachment_draft_uploads SET sending_start_seconds=sending_start_seconds-1 WHERE token='\(token.uuidString)' AND sending_start_seconds IS NOT NULL"
        guard sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK, sqlite3_changes(handle) == 1 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func exitedProcessID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        let pid = process.processIdentifier
        process.waitUntilExit()
        guard kill(pid, 0) != 0, errno == ESRCH else { throw CocoaError(.fileReadUnknown) }
        return pid
    }

    private func fixture(
        at sandbox: URL,
        now: Date,
        grace: TimeInterval = 60,
        fault: AttachmentLifecycleFaultPoint? = nil
    ) throws -> (AttachmentStore, AttachmentReferenceRepository, AttachmentLifecycle) {
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments", directoryHint: .isDirectory))
        let repository = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        let lifecycle = AttachmentLifecycle(
            store: store,
            references: repository,
            configuration: .init(quarantineGracePeriod: grace, stagedUploadLifetime: 60),
            clock: { now },
            faultInjector: { point in if point == fault { throw InjectedAttachmentFailure.crash } }
        )
        return (store, repository, lifecycle)
    }

    @Test func sharedBlobIsQuarantinedOnlyAfterLastMessageReference() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: now)
        let firstOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let secondOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let bytes = Data("shared".utf8)

        let upload = try await lifecycle.stage(data: bytes, filename: "shared.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(upload, to: firstOwner)
        try await lifecycle.addReference(metadata, owner: secondOwner)
        #expect(try await repository.referenceCount(blobID: metadata.id) == 2)

        try await lifecycle.removeReference(blobID: metadata.id, owner: firstOwner)
        #expect(try await store.containsActive(id: metadata.id))
        #expect(try await repository.blob(id: metadata.id)?.state == .active)

        try await lifecycle.removeReference(blobID: metadata.id, owner: secondOwner)
        #expect(try await store.containsQuarantined(id: metadata.id))
        #expect(try await repository.blob(id: metadata.id)?.state == .quarantined)
    }

    @Test(arguments: [false, true])
    func newReferenceRejectsCorruptExistingBlob(quarantined: Bool) async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_100))
        let first = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let second = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let bytes = Data("original".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(upload, to: first)
        if quarantined { try await lifecycle.removeReference(blobID: metadata.id, owner: first) }
        let root = sandbox.appending(path: "attachments")
        let base = quarantined ? root.appending(path: "quarantine") : root
        let blob = base.appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
        let altered = Data("tampered".utf8) // Same length: a size-only check would miss this.
        try altered.write(to: blob)

        await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
            try await lifecycle.addReference(metadata, owner: second)
        }
        #expect(try await !repository.isReferenced(blobID: metadata.id, owner: second))
        #expect(try await repository.blob(id: metadata.id)?.state == (quarantined ? .quarantined : .active))
        #expect(try Data(contentsOf: blob) == altered)
        if quarantined { #expect(try await !store.containsActive(id: metadata.id)) }
    }

    @Test func mismatchedReceivedBytesAreRejectedBeforeInstallation() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_200))
        let expected = Data("expected".utf8), received = Data("tampered".utf8)
        let metadata = AttachmentMetadata(id: digest(expected), filename: "file.txt", mimeType: "text/plain",
            byteCount: Int64(expected.count), kind: .document)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
            try await lifecycle.addReference(metadata, data: received, owner: owner)
        }
        let wrongSize = AttachmentMetadata(id: metadata.id, filename: metadata.filename, mimeType: metadata.mimeType,
            byteCount: metadata.byteCount + 1, kind: metadata.kind)
        await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
            try await lifecycle.addReference(wrongSize, data: expected, owner: owner)
        }
        #expect(try await !store.containsActive(id: digest(received)))
        #expect(try await !store.containsActive(id: metadata.id))
        #expect(try await !repository.isReferenced(blobID: metadata.id, owner: owner))
    }

    @Test func receivedBytesDoNotReferenceACorruptExistingBlob() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_220))
        let bytes = Data("original".utf8), altered = Data("tampered".utf8)
        let first = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let second = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(upload, to: first)
        let blob = sandbox.appending(path: "attachments").appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
        try altered.write(to: blob)
        await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
            try await lifecycle.addReference(metadata, data: bytes, owner: second)
        }
        #expect(try await !repository.isReferenced(blobID: metadata.id, owner: second))
        #expect(try Data(contentsOf: blob) == altered)
    }

    @Test(arguments: [0, 262_143, 262_144, 524_290], [false, true])
    func restagingDetectsCorruptionAcrossChunkBoundaries(offset: Int, corruptActive: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data(repeating: 0x5a, count: 524_291)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "file.txt")
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_223))
        let upload = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(upload)
        _ = try await store.ingest(prepared: prepared, createdAt: Date())
        let root = sandbox.appending(path: "attachments")
        let active = root.appending(path: String(prepared.digest.prefix(2))).appending(path: prepared.digest)
        let quarantined = root.appending(path: "quarantine").appending(path: String(prepared.digest.prefix(2)))
            .appending(path: prepared.digest)
        var altered = bytes; altered[offset] ^= 1
        try altered.write(to: corruptActive ? active : quarantined)
        await #expect(throws: AttachmentStoreError.corrupt(prepared.digest)) {
            _ = try await lifecycle.stage(prepared: prepared)
        }
        #expect(try Data(contentsOf: active) == (corruptActive ? altered : bytes))
        #expect(try Data(contentsOf: quarantined) == (corruptActive ? bytes : altered))
        #expect(try await repository.uploads().isEmpty)
    }

    @Test(arguments: ["symlink", "file"])
    func receivedBytesRejectUnsafeShardWithoutWritingOutside(kind: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "attachments")
        let outside = sandbox.appending(path: "outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let bytes = Data("incoming".utf8), id = digest(bytes)
        let shard = root.appending(path: String(id.prefix(2)))
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: shard, withDestinationURL: outside) }
        else { try Data("keep".utf8).write(to: shard) }
        let store = AttachmentStore(rootURL: root)
        await #expect(throws: AttachmentStoreError.corrupt("unsafe-prefix-directory")) {
            _ = try await store.ingest(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        if kind == "file" { #expect(try Data(contentsOf: shard) == Data("keep".utf8)) }
    }

    @Test func selectedFileDoesNotReuseCorruptExistingBlob() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data("original".utf8), altered = Data("tampered".utf8)
        let source = sandbox.appending(path: "selected.txt"); try bytes.write(to: source)
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_224))
        let original = try await lifecycle.stage(fileURL: source)
        let blob = sandbox.appending(path: "attachments").appending(path: String(original.metadata.id.prefix(2)))
            .appending(path: original.metadata.id)
        try altered.write(to: blob)
        await #expect(throws: AttachmentStoreError.corrupt(original.metadata.id)) {
            _ = try await lifecycle.stage(fileURL: source)
        }
        #expect(try await repository.uploads().count == 1)
        #expect(try Data(contentsOf: blob) == altered)
        #expect(try await store.containsActive(id: original.metadata.id))
    }

    @Test func selectedFileRejectsSymlinkShardWithoutWritingOutside() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data("selected".utf8), id = digest(bytes)
        let source = sandbox.appending(path: "selected.txt"); try bytes.write(to: source)
        let root = sandbox.appending(path: "attachments"), outside = sandbox.appending(path: "outside")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appending(path: String(id.prefix(2))), withDestinationURL: outside)
        let store = AttachmentStore(rootURL: root)
        await #expect(throws: AttachmentStoreError.corrupt("unsafe-prefix-directory")) {
            _ = try await store.ingest(fileURL: source)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func selectedFileRejectsFIFOWithoutWaitingForAWriter() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let source = sandbox.appending(path: "input.txt")
        #expect(mkfifo(source.path, 0o600) == 0)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments"))
        await #expect(throws: AttachmentStoreError.notRegularFile) {
            _ = try await store.ingest(fileURL: source)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func restagingDuplicateVideoPreservesBytesWithBoundedValidation() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let benchmark = ProcessInfo.processInfo.environment["FILICON_ATTACHMENT_BENCHMARK"] == "1"
        let count = benchmark ? Int(AttachmentLimits.videoBytes) : 1_024 * 1_024 + 17
        let bytes = Data(repeating: 0x5a, count: count)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "clip.mov")
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_225))
        let original = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(original)
        _ = try await store.ingest(prepared: prepared, createdAt: Date())
        let start = ContinuousClock.now
        let restored = try await lifecycle.stage(prepared: prepared)
        if benchmark {
            let duration = start.duration(to: .now).components
            var usage = rusage(); _ = getrusage(RUSAGE_SELF, &usage)
            print("Attachment benchmark: bytes=\(count), seconds=\(Double(duration.seconds) + Double(duration.attoseconds) / 1e18), peakRSSBytes=\(usage.ru_maxrss)")
        }
        #expect(restored.metadata.id == prepared.digest)
        #expect(try await repository.upload(token: restored.id) != nil)
        #expect(try await store.containsActive(id: prepared.digest))
        #expect(try await !store.containsQuarantined(id: prepared.digest))
    }

    @Test(arguments: ["restore", "quarantine"], ["active", "quarantine", "none"])
    func duplicateCopiesAreVerifiedBeforeRemovingEither(operation: String, corrupt: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_250))
        let bytes = Data("original".utf8), altered = Data("tampered".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        try await store.quarantine(id: upload.metadata.id)
        _ = try await store.ingest(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let root = sandbox.appending(path: "attachments")
        let active = root.appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantined = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        if corrupt == "active" { try altered.write(to: active) }
        if corrupt == "quarantine" { try altered.write(to: quarantined) }
        if corrupt == "none" {
            if operation == "restore" { try await store.restore(id: upload.metadata.id) }
            else { try await store.quarantine(id: upload.metadata.id) }
            let kept = operation == "restore" ? active : quarantined
            let removed = operation == "restore" ? quarantined : active
            #expect(try Data(contentsOf: kept) == bytes)
            #expect(!FileManager.default.fileExists(atPath: removed.path))
        } else {
            await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
                if operation == "restore" { try await store.restore(id: upload.metadata.id) }
                else { try await store.quarantine(id: upload.metadata.id) }
            }
            #expect(try Data(contentsOf: active) == (corrupt == "active" ? altered : bytes))
            #expect(try Data(contentsOf: quarantined) == (corrupt == "quarantine" ? altered : bytes))
        }
    }

    @Test(arguments: ["restore", "quarantine"])
    func duplicateDirectoryIsNeverRemovedAsAnAttachment(operation: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_275))
        let upload = try await lifecycle.stage(data: Data("original".utf8), filename: "file.txt", declaredMIMEType: "text/plain")
        let root = sandbox.appending(path: "attachments")
        let active = root.appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantined = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        if operation == "quarantine" { try await store.quarantine(id: upload.metadata.id) }
        let directory = operation == "restore" ? quarantined : active
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sentinel = directory.appending(path: "keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
            if operation == "restore" { try await store.restore(id: upload.metadata.id) }
            else { try await store.quarantine(id: upload.metadata.id) }
        }
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
    }

    @Test(arguments: ["restore", "quarantine"], ["symlink", "hardlink"])
    func linkedDuplicateIsNeverRemovedAsAnAttachment(operation: String, kind: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_280))
        let upload = try await lifecycle.stage(data: Data("original".utf8), filename: "file.txt", declaredMIMEType: "text/plain")
        let root = sandbox.appending(path: "attachments")
        let active = root.appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantined = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        if operation == "quarantine" { try await store.quarantine(id: upload.metadata.id) }
        let link = operation == "restore" ? quarantined : active
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = sandbox.appending(path: "outside.txt")
        try Data("keep".utf8).write(to: sentinel)
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: sentinel) }
        else { try FileManager.default.linkItem(at: sentinel, to: link) }
        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
            if operation == "restore" { try await store.restore(id: upload.metadata.id) }
            else { try await store.quarantine(id: upload.metadata.id) }
        }
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
        var info = stat()
        #expect(lstat(link.path, &info) == 0)
    }

    @Test func cancelledCleanupStillQuarantinesVerifiedDuplicates() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_290))
        let bytes = Data("original".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        try await store.quarantine(id: upload.metadata.id)
        _ = try await store.ingest(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await lifecycle.abort(upload)
        }.value
        #expect(try await repository.upload(token: upload.id) == nil)
        #expect(try await repository.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test func reconciliationPreservesTheValidQuarantineWhenActiveDuplicateIsCorrupt() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_295))
        let bytes = Data("original".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(upload, to: owner)
        try await store.quarantine(id: upload.metadata.id)
        _ = try await store.ingest(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let root = sandbox.appending(path: "attachments")
        let active = root.appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantined = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        try Data("tampered".utf8).write(to: active)
        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) { _ = try await lifecycle.reconcile() }
        #expect(try Data(contentsOf: quarantined) == bytes)
        #expect(try await repository.isReferenced(blobID: upload.metadata.id, owner: owner))
        try bytes.write(to: active)
        _ = try await lifecycle.reconcile()
        #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == bytes)
        #expect(!FileManager.default.fileExists(atPath: quarantined.path))
    }

    @Test func corruptStagedBlobCannotBeCommittedAndCanBeRetriedAfterRepair() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_300))
        let bytes = Data("original".utf8), altered = Data("tampered".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        try altered.write(to: blob)

        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
            _ = try await lifecycle.commit(upload, to: owner)
        }
        #expect(try await repository.upload(token: upload.id) != nil)
        #expect(try await !repository.isReferenced(blobID: upload.metadata.id, owner: owner))
        try bytes.write(to: blob)
        _ = try await lifecycle.commit(upload, to: owner)
        #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test func corruptDraftPreventsTheEntireSendHandoffUntilRepair() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_400))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: messageID) }
        let good = try await lifecycle.stage(data: Data("good".utf8), filename: "good.txt", declaredMIMEType: "text/plain")
        let bytes = Data("original".utf8)
        let damaged = try await lifecycle.stage(data: bytes, filename: "damaged.txt", declaredMIMEType: "text/plain")
        for upload in [good, damaged] { try await lifecycle.claimDraft(upload, owner: owner) }
        let blob = sandbox.appending(path: "attachments").appending(path: String(damaged.metadata.id.prefix(2)))
            .appending(path: damaged.metadata.id)
        try Data("tampered".utf8).write(to: blob)

        await #expect(throws: AttachmentStoreError.corrupt(damaged.metadata.id)) {
            try await lifecycle.prepareDraftSend([good, damaged], owner: owner, messageID: messageID)
        }
        #expect(try await repository.draftUpload(token: good.id)?.sendingMessageID == nil)
        #expect(try await repository.draftUpload(token: damaged.id)?.sendingMessageID == nil)
        try bytes.write(to: blob)
        try await lifecycle.prepareDraftSend([good, damaged], owner: owner, messageID: messageID)
        #expect(try await repository.draftUpload(token: good.id)?.sendingMessageID == messageID)
        #expect(try await repository.draftUpload(token: damaged.id)?.sendingMessageID == messageID)
    }

    @Test func recoveryKeepsCorruptSentDraftUntilItIsRepaired() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_500))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: messageID) }
        let bytes = Data("original".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "file.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.prepareDraftSend([upload], owner: owner, messageID: messageID)
        AttachmentLifecycle.finishDraftSend(messageID: messageID)
        let conversation = Conversation(id: owner.conversationID,
            messages: [ChatMessage(id: messageID, role: .user, text: "sent", attachments: [upload.metadata])])
        let messageOwner = AttachmentReferenceOwner(conversationID: owner.conversationID, messageID: messageID)
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        try Data("tampered".utf8).write(to: blob)

        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
            _ = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        }
        #expect(try await repository.draftUpload(token: upload.id)?.sendingMessageID == messageID)
        #expect(try await !repository.isReferenced(blobID: upload.metadata.id, owner: messageOwner))
        try bytes.write(to: blob)
        let report = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(report.committedAttachments == 1)
        #expect(try await repository.draftUpload(token: upload.id) == nil)
        #expect(try await lifecycle.data(for: upload.metadata, owner: messageOwner) == bytes)
    }

    @Test(arguments: [false, true])
    func invalidSendDoesNotBlockRecoveryOfAnotherSavedSend(mismatchedTranscript: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_600))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let badID = UUID(), goodID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: badID); AttachmentLifecycle.finishDraftSend(messageID: goodID) }
        let badBytes = Data("original".utf8), goodBytes = Data("healthy".utf8)
        let bad = try await lifecycle.stage(data: badBytes, filename: "bad.txt", declaredMIMEType: "text/plain")
        let good = try await lifecycle.stage(data: goodBytes, filename: "good.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(bad, owner: owner)
        try await lifecycle.claimDraft(good, owner: owner)
        try await lifecycle.prepareDraftSend([bad], owner: owner, messageID: badID)
        try await lifecycle.prepareDraftSend([good], owner: owner, messageID: goodID)
        AttachmentLifecycle.finishDraftSend(messageID: badID)
        AttachmentLifecycle.finishDraftSend(messageID: goodID)
        let conversation = Conversation(id: owner.conversationID, messages: [
            ChatMessage(id: badID, role: .user, text: "bad", attachments: [bad.metadata]),
            ChatMessage(id: goodID, role: .user, text: "good", attachments: [good.metadata]),
        ])
        let observedConversation = mismatchedTranscript ? Conversation(id: owner.conversationID, messages: [
            ChatMessage(id: badID, role: .assistant, text: "bad", attachments: [bad.metadata]),
            ChatMessage(id: goodID, role: .user, text: "good", attachments: [good.metadata]),
        ]) : conversation
        let blob = sandbox.appending(path: "attachments").appending(path: String(bad.metadata.id.prefix(2)))
            .appending(path: bad.metadata.id)
        if !mismatchedTranscript { try Data("tampered".utf8).write(to: blob) }
        let goodOwner = AttachmentReferenceOwner(conversationID: owner.conversationID, messageID: goodID)
        let badOwner = AttachmentReferenceOwner(conversationID: owner.conversationID, messageID: badID)

        if mismatchedTranscript {
            await #expect(throws: PersistenceError.corrupt(operation: "attachment draft send transcript mismatch")) {
                _ = try await lifecycle.recoverDraftSends { id in id == observedConversation.id ? observedConversation : nil }
            }
        } else {
            await #expect(throws: AttachmentStoreError.corrupt(bad.metadata.id)) {
                _ = try await lifecycle.recoverDraftSends { id in id == observedConversation.id ? observedConversation : nil }
            }
        }
        #expect(try await repository.draftUpload(token: bad.id)?.sendingMessageID == badID)
        #expect(try await !repository.isReferenced(blobID: bad.metadata.id, owner: badOwner))
        #expect(try await repository.draftUpload(token: good.id) == nil)
        #expect(try await lifecycle.data(for: good.metadata, owner: goodOwner) == goodBytes)
        try badBytes.write(to: blob)
        let retry = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(retry.committedAttachments == 1)
        #expect(try await lifecycle.data(for: bad.metadata, owner: badOwner) == badBytes)
    }

    @Test(arguments: [false, true])
    func ownerScopedRecoveryIgnoresOtherConversationsAndAccounts(differentAccount: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 10_700))
        let goodOwner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let badOwner = AttachmentDraftOwner(accountID: differentAccount ? "account-b" : "account-a", conversationID: UUID())
        let goodID = UUID(), badID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: goodID); AttachmentLifecycle.finishDraftSend(messageID: badID) }
        let goodBytes = Data("healthy".utf8), badBytes = Data("original".utf8)
        let bad = try await lifecycle.stage(data: badBytes, filename: "bad.txt", declaredMIMEType: "text/plain")
        let good = try await lifecycle.stage(data: goodBytes, filename: "good.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(bad, owner: badOwner)
        try await lifecycle.claimDraft(good, owner: goodOwner)
        try await lifecycle.prepareDraftSend([bad], owner: badOwner, messageID: badID)
        try await lifecycle.prepareDraftSend([good], owner: goodOwner, messageID: goodID)
        AttachmentLifecycle.finishDraftSend(messageID: goodID)
        AttachmentLifecycle.finishDraftSend(messageID: badID)
        let goodConversation = Conversation(id: goodOwner.conversationID,
            messages: [ChatMessage(id: goodID, role: .user, text: "good", attachments: [good.metadata])])
        let badConversation = Conversation(id: badOwner.conversationID,
            messages: [ChatMessage(id: badID, role: .user, text: "bad", attachments: [bad.metadata])])
        let blob = sandbox.appending(path: "attachments").appending(path: String(bad.metadata.id.prefix(2)))
            .appending(path: bad.metadata.id)
        try Data("tampered".utf8).write(to: blob)

        let report = try await lifecycle.recoverDraftSends(owner: goodOwner) { id in
            guard id == goodConversation.id else { throw PersistenceError.corrupt(operation: "unexpected conversation") }
            return goodConversation
        }
        #expect(report.committedAttachments == 1)
        #expect(try await repository.draftUpload(token: bad.id)?.sendingMessageID == badID)
        #expect(try await repository.draftUpload(token: good.id) == nil)
        #expect(try await lifecycle.data(for: good.metadata,
            owner: .init(conversationID: goodOwner.conversationID, messageID: goodID)) == goodBytes)
        await #expect(throws: AttachmentStoreError.corrupt(bad.metadata.id)) {
            _ = try await lifecycle.recoverDraftSends { id in id == badConversation.id ? badConversation : nil }
        }
        try badBytes.write(to: blob)
        let retry = try await lifecycle.recoverDraftSends { id in id == badConversation.id ? badConversation : nil }
        #expect(retry.committedAttachments == 1)
    }

    @Test func repositoryPersistsStagingAndMessageReferenceSchemaAcrossReopen() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 20_000)
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: now)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let upload = try await lifecycle.stage(data: Data("durable".utf8), filename: "d.txt", declaredMIMEType: "text/plain")
        #expect(try await repository.upload(token: upload.id) != nil)
        _ = try await lifecycle.commit(upload, to: owner)

        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.upload(token: upload.id) == nil)
        #expect(try await reopened.isReferenced(blobID: upload.metadata.id, owner: owner))
        #expect(try await reopened.blob(id: upload.metadata.id)?.state == .active)
    }

    @Test func durableDraftClaimsSurviveExpirationAndRemainAccountScoped() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 21_000)
        let (_, _, lifecycle) = try fixture(at: sandbox, now: now, grace: 0)
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let otherAccount = AttachmentDraftOwner(accountID: "account-b", conversationID: owner.conversationID)
        let bytes = Data("durable draft bytes".utf8)
        let claimed = try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        let unclaimed = try await lifecycle.stage(data: Data("abandoned".utf8), filename: "abandoned.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(claimed, owner: owner)
        try await lifecycle.claimDraft(claimed, owner: owner)
        try setUploadOwner(at: sandbox, token: claimed.id, pid: 0)
        try setUploadOwner(at: sandbox, token: unclaimed.id, pid: 0)

        let (store, index, reopened) = try fixture(at: sandbox, now: now.addingTimeInterval(120), grace: 0)
        _ = try await reopened.reconcile()
        _ = try await reopened.collectGarbage()
        let restored = try await reopened.draftUploads(owner: owner)
        #expect(restored.map(\.upload.id) == [claimed.id])
        #expect(restored.first?.owner == owner)
        #expect(restored.first?.upload.metadata.id == claimed.metadata.id)
        #expect(try await reopened.draftUploads(owner: otherAccount).isEmpty)
        #expect(try await index.upload(token: claimed.id) != nil)
        #expect(try await index.upload(token: unclaimed.id) == nil)
        #expect(try await store.data(for: claimed.metadata) == bytes)
    }

    @Test func draftClaimCannotBeStolenOrAccidentallyAbortedOrPublishedToAnotherConversation() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 22_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let other = AttachmentDraftOwner(accountID: "account-b", conversationID: UUID())
        let upload = try await lifecycle.stage(data: Data("draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        await #expect(throws: (any Error).self) { try await lifecycle.claimDraft(upload, owner: other) }
        await #expect(throws: (any Error).self) { try await lifecycle.abort(upload) }
        await #expect(throws: (any Error).self) { try await lifecycle.abortDraft(upload, owner: other) }
        await #expect(throws: (any Error).self) {
            _ = try await lifecycle.commit(upload, to: .init(conversationID: other.conversationID, messageID: UUID()))
        }
        #expect(try await lifecycle.draftUploads(owner: owner).map(\.upload.id) == [upload.id])
        try await lifecycle.abortDraft(upload, owner: owner)
        #expect(try await lifecycle.draftUploads(owner: owner).isEmpty)
        #expect(try await index.upload(token: upload.id) == nil)
    }

    @Test(arguments: ["", "account-a\0foreign", "account-a\nforeign", String(repeating: "x", count: 1_025)])
    func invalidDraftAccountIDsCannotAliasAnotherAccount(account: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 22_500))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let invalid = AttachmentDraftOwner(accountID: account, conversationID: owner.conversationID)
        let upload = try await lifecycle.stage(data: Data("private draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        await #expect(throws: (any Error).self) { try await lifecycle.claimDraft(upload, owner: invalid) }
        await #expect(throws: (any Error).self) { _ = try await index.draftUploads(owner: invalid) }
        #expect(try await index.draftUploads(owner: owner).map(\.upload.id) == [upload.id])
    }

    @Test func committingDraftUploadTransfersItsClaimToTheMessage() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 23_000))
        let draftOwner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let messageOwner = AttachmentReferenceOwner(conversationID: draftOwner.conversationID, messageID: UUID())
        let upload = try await lifecycle.stage(data: Data("published".utf8), filename: "a.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: draftOwner)
        try await lifecycle.prepareDraftSend([upload], owner: draftOwner, messageID: messageOwner.messageID)
        _ = try await lifecycle.commit(upload, to: messageOwner)
        #expect(try await lifecycle.draftUploads(owner: draftOwner).isEmpty)
        #expect(try await index.upload(token: upload.id) == nil)
        #expect(try await index.isReferenced(blobID: upload.metadata.id, owner: messageOwner))
    }

    @Test func draftSendMarkersAreAtomicAndFenceTheExactMessage() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 24_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let foreign = AttachmentDraftOwner(accountID: "account-b", conversationID: UUID())
        let first = try await lifecycle.stage(data: Data("first".utf8), filename: "a.txt", declaredMIMEType: "text/plain")
        let second = try await lifecycle.stage(data: Data("second".utf8), filename: "b.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(first, owner: owner)
        try await lifecycle.claimDraft(second, owner: foreign)
        let message = UUID()
        await #expect(throws: (any Error).self) { try await lifecycle.prepareDraftSend([first, second], owner: owner, messageID: message) }
        #expect(try await index.draftUpload(token: first.id)?.sendingMessageID == nil)
        try await lifecycle.prepareDraftSend([first], owner: owner, messageID: message)
        let prepared = try #require(try await index.draftUpload(token: first.id))
        #expect(prepared.sendingMessageID == message)
        #expect(prepared.sendingProcessID == getpid())
        await #expect(throws: (any Error).self) { try await lifecycle.abortDraft(first, owner: owner) }
        await #expect(throws: (any Error).self) { try await lifecycle.clearDraftSend([first], owner: owner, messageID: UUID()) }
        await #expect(throws: (any Error).self) {
            _ = try await lifecycle.commit(first, to: .init(conversationID: owner.conversationID, messageID: UUID()))
        }
        #expect(try await index.draftUpload(token: first.id)?.sendingMessageID == message)
        try await lifecycle.clearDraftSend([first], owner: owner, messageID: message)
        try await lifecycle.abortDraft(first, owner: owner)
        #expect(try await index.draftUpload(token: first.id) == nil)
        #expect(try await index.draftUpload(token: second.id) != nil)
    }

    @Test func recoveryDistinguishesDeadUnsentDeadCommittedAndLiveDraftSends() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 25_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let unsent = try await lifecycle.stage(data: Data("unsent".utf8), filename: "unsent.txt", declaredMIMEType: "text/plain")
        let committed = try await lifecycle.stage(data: Data("committed".utf8), filename: "committed.txt", declaredMIMEType: "text/plain")
        let live = try await lifecycle.stage(data: Data("live".utf8), filename: "live.txt", declaredMIMEType: "text/plain")
        for upload in [unsent, committed, live] { try await lifecycle.claimDraft(upload, owner: owner) }
        let unsentID = UUID(), committedID = UUID(), liveID = UUID()
        try await lifecycle.prepareDraftSend([unsent], owner: owner, messageID: unsentID)
        try await lifecycle.prepareDraftSend([committed], owner: owner, messageID: committedID)
        try await lifecycle.prepareDraftSend([live], owner: owner, messageID: liveID)
        let deadPID = try exitedProcessID()
        try setDraftSendProcess(at: sandbox, token: unsent.id, pid: deadPID)
        try setDraftSendProcess(at: sandbox, token: committed.id, pid: deadPID)
        let message = ChatMessage(id: committedID, role: .user, text: "sent", attachments: [committed.metadata])
        let conversation = Conversation(id: owner.conversationID, messages: [message])
        let report = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(report.restoredDrafts == 1 && report.committedAttachments == 1 && report.waitingForLiveSends == 1)
        #expect(try await index.draftUpload(token: unsent.id)?.sendingMessageID == nil)
        #expect(try await index.draftUpload(token: committed.id) == nil)
        #expect(try await index.isReferenced(blobID: committed.metadata.id,
            owner: .init(conversationID: owner.conversationID, messageID: committedID)))
        #expect(try await index.draftUpload(token: live.id)?.sendingMessageID == liveID)
        let repeated = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(repeated.restoredDrafts == 0 && repeated.committedAttachments == 0 && repeated.waitingForLiveSends == 1)
    }

    @Test func recoveryKeepsAClaimWhenTheSavedMessageDoesNotMatch() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 26_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        let upload = try await lifecycle.stage(data: Data("expected".utf8), filename: "expected.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.prepareDraftSend([upload], owner: owner, messageID: messageID)
        try setDraftSendProcess(at: sandbox, token: upload.id, pid: exitedProcessID())
        let conversation = Conversation(id: owner.conversationID,
            messages: [ChatMessage(id: messageID, role: .user, text: "different message")])
        await #expect(throws: (any Error).self) {
            _ = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        }
        #expect(try await index.draftUpload(token: upload.id)?.sendingMessageID == messageID)
        #expect(try await index.upload(token: upload.id) != nil)
    }

    @Test func recoveryDistinguishesAReusedProcessIDFromTheOriginalSender() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 26_500))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        let upload = try await lifecycle.stage(data: Data("pending".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.prepareDraftSend([upload], owner: owner, messageID: messageID)
        let original = try #require(try await index.draftUpload(token: upload.id))
        try #require(original.sendingProcessStartSeconds != nil && original.sendingProcessStartMicroseconds != nil)
        try ageDraftSendIdentity(at: sandbox, token: upload.id)
        let conversation = Conversation(id: owner.conversationID)
        let report = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(report.restoredDrafts == 1 && report.waitingForLiveSends == 0)
        #expect(try await index.draftUpload(token: upload.id)?.sendingMessageID == nil)
    }

    @Test func finishedSendCanRecoverWithoutRestartingItsStillRunningProcess() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 26_750))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        defer { AttachmentLifecycle.finishDraftSend(messageID: messageID) }
        let upload = try await lifecycle.stage(data: Data("pending".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.prepareDraftSend([upload], owner: owner, messageID: messageID)
        let conversation = Conversation(id: owner.conversationID)
        let active = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(active.waitingForLiveSends == 1 && active.restoredDrafts == 0)
        #expect(try await index.draftUpload(token: upload.id)?.sendingMessageID == messageID)
        AttachmentLifecycle.finishDraftSend(messageID: messageID)
        let finished = try await lifecycle.recoverDraftSends { id in id == conversation.id ? conversation : nil }
        #expect(finished.waitingForLiveSends == 0 && finished.restoredDrafts == 1)
        #expect(try await index.draftUpload(token: upload.id)?.sendingMessageID == nil)
    }

    @Test func restoringDraftRejectsCorruptBytesWithoutDiscardingItsClaim() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 27_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let upload = try await lifecycle.stage(data: Data("original".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.validateDraftUpload(upload, owner: owner)
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        try Data("tampered".utf8).write(to: blob, options: .atomic)
        await #expect(throws: (any Error).self) { try await lifecycle.validateDraftUpload(upload, owner: owner) }
        #expect(try await index.draftUpload(token: upload.id) != nil)
    }

    @Test func restoredDraftValidationChecksEveryChunkOfALargeBlob() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 27_500))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        var bytes = Data(repeating: 0x61, count: 2_000_123)
        let upload = try await lifecycle.stage(data: bytes, filename: "large.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        try await lifecycle.validateDraftUpload(upload, owner: owner)
        bytes[bytes.count - 1] = 0x62
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        try bytes.write(to: blob, options: .atomic)
        await #expect(throws: (any Error).self) { try await lifecycle.validateDraftUpload(upload, owner: owner) }
    }

    @Test(arguments: ["symlink", "hardlink"])
    func restoredDraftRejectsLinkedBlobWithoutChangingItsTarget(mode: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 27_750))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID())
        let bytes = Data("unchanged target".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(upload, owner: owner)
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2)))
            .appending(path: upload.metadata.id)
        let target = sandbox.appending(path: "other-file")
        try bytes.write(to: target)
        try FileManager.default.removeItem(at: blob)
        if mode == "symlink" { try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: target) }
        else { try #require(Darwin.link(target.path, blob.path) == 0) }
        await #expect(throws: (any Error).self) { try await lifecycle.validateDraftUpload(upload, owner: owner) }
        #expect(try Data(contentsOf: target) == bytes)
        #expect(try await index.draftUpload(token: upload.id) != nil)
    }

    @Test func rollbackCloneRecoversOnEitherSideOfTranscriptRemoval() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, index, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 28_000))
        let owner = AttachmentDraftOwner(accountID: "account-a", conversationID: UUID()), messageID = UUID()
        let messageOwner = AttachmentReferenceOwner(conversationID: owner.conversationID, messageID: messageID)
        let bytes = Data("preserve rollback bytes".utf8)
        let staged = try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        try await lifecycle.claimDraft(staged, owner: owner)
        try await lifecycle.prepareDraftSend([staged], owner: owner, messageID: messageID)
        let metadata = try await lifecycle.commit(staged, to: messageOwner)
        let beforeRemoval = try #require(try await lifecycle.preserveReferenceAsDraft(metadata, messageOwner: messageOwner, draftOwner: owner))
        try setDraftSendProcess(at: sandbox, token: beforeRemoval.id, pid: exitedProcessID())
        let saved = Conversation(id: owner.conversationID,
            messages: [ChatMessage(id: messageID, role: .user, text: "saved", attachments: [metadata])])
        let kept = try await lifecycle.recoverDraftSends { id in id == saved.id ? saved : nil }
        #expect(kept.committedAttachments == 1)
        #expect(try await index.draftUpload(token: beforeRemoval.id) == nil)
        #expect(try await index.referenceCount(blobID: metadata.id) == 1)

        let afterRemoval = try #require(try await lifecycle.preserveReferenceAsDraft(metadata, messageOwner: messageOwner, draftOwner: owner))
        try await lifecycle.removeReference(blobID: metadata.id, owner: messageOwner)
        try setDraftSendProcess(at: sandbox, token: afterRemoval.id, pid: exitedProcessID())
        let rolledBack = Conversation(id: owner.conversationID)
        let recovered = try await lifecycle.recoverDraftSends { id in id == rolledBack.id ? rolledBack : nil }
        #expect(recovered.restoredDrafts == 1)
        #expect(try await index.draftUpload(token: afterRemoval.id)?.sendingMessageID == nil)
        try await lifecycle.validateDraftUpload(afterRemoval, owner: owner)
        #expect(try await index.referenceCount(blobID: metadata.id) == 0)
    }

    @Test func reconcileAdoptsBlobLeftBeforeUploadDatabaseWrite() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 30_000)
        let (_, _, crashing) = try fixture(at: sandbox, now: now, fault: .afterBlobWriteBeforeUploadIndex)
        await #expect(throws: InjectedAttachmentFailure.self) {
            _ = try await crashing.stage(data: Data("orphan".utf8), filename: "o.txt", declaredMIMEType: "text/plain")
        }

        let (store, repository, recovered) = try fixture(at: sandbox, now: now)
        let report = try await recovered.reconcile()
        let id = digest(Data("orphan".utf8))
        #expect(report.quarantinedUnindexedBlobs == 1)
        #expect(try await store.containsQuarantined(id: id))
        #expect(try await repository.blob(id: id)?.state == .quarantined)
    }

    @Test func reconciliationAndCollectionPreserveLiveStagedUploads() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 35_000)
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: now, grace: 0)
        let bytes = Data("pending draft".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")

        _ = try await lifecycle.reconcile()
        _ = try await lifecycle.collectGarbage()
        #expect(try await repository.upload(token: upload.id) != nil)
        #expect(try await store.containsActive(id: upload.metadata.id))
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(upload, to: owner)
        #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test func collectionPreservesRestagedPreviouslyQuarantinedBlob() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 36_000)
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: now, grace: 0)
        let bytes = Data("restaged draft".utf8)
        let first = try await lifecycle.stage(data: bytes, filename: "first.txt", declaredMIMEType: "text/plain")
        try await lifecycle.abort(first)
        let second = try await lifecycle.stage(data: bytes, filename: "second.txt", declaredMIMEType: "text/plain")

        _ = try await lifecycle.collectGarbage()
        #expect(try await store.containsActive(id: second.metadata.id))
        #expect(try await repository.blob(id: second.metadata.id)?.state == .active)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(second, to: owner)
        #expect(try await lifecycle.data(for: second.metadata, owner: owner) == bytes)
    }

    @Test(arguments: ["data", "prepared"])
    func localQuotaDoesNotDoubleChargeAQuarantinedBlobWhenRestaging(mode: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments"))
        let references = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "index.sqlite"))
        let bytes = Data("1234567890".utf8)
        let lifecycle = AttachmentLifecycle(store: store, references: references, configuration: .init(quotaCheck: { usage, requested in
            guard usage.activeBytes + usage.quarantinedBytes + usage.stagedBytes + requested <= 10 else {
                throw StorageQuotaError.totalExceeded(limit: 10, projected: usage.activeBytes + usage.quarantinedBytes + usage.stagedBytes + requested)
            }
        }))
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "same.txt")
        let first = try await lifecycle.stage(prepared: prepared)
        try await lifecycle.abort(first)
        let second: StagedAttachment
        if mode == "data" { second = try await lifecycle.stage(data: bytes, filename: "same.txt", declaredMIMEType: "text/plain") }
        else { second = try await lifecycle.stage(prepared: prepared) }
        #expect(second.metadata.id == first.metadata.id)
        let inventory = try await store.inventory()
        #expect(inventory.active[first.metadata.id] == 10)
        #expect(inventory.quarantined[first.metadata.id] == nil)
    }

    @Test func abortDoesNotQuarantineAnotherUploadAfterInterruptedAbort() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 36_500)
        let bytes = Data("shared draft".utf8)
        let (_, _, interrupted) = try fixture(at: sandbox, now: now, fault: .afterAbortDatabase)
        let old = try await interrupted.stage(data: bytes, filename: "old.txt", declaredMIMEType: "text/plain")
        await #expect(throws: InjectedAttachmentFailure.self) { try await interrupted.abort(old) }
        let (store, _, lifecycle) = try fixture(at: sandbox, now: now)
        let first = try await lifecycle.stage(data: bytes, filename: "first.txt", declaredMIMEType: "text/plain")
        let second = try await lifecycle.stage(data: bytes, filename: "second.txt", declaredMIMEType: "text/plain")
        try await lifecycle.abort(first)
        #expect(try await store.data(for: second.metadata) == bytes)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(second, to: owner)
        #expect(try await lifecycle.data(for: second.metadata, owner: owner) == bytes)
    }

    @Test func expiringOneUploadPreservesNewerUploadAfterInterruptedAbort() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 36_600)
        let bytes = Data("shared expiring draft".utf8)
        let (_, _, interrupted) = try fixture(at: sandbox, now: start, fault: .afterAbortDatabase)
        let old = try await interrupted.stage(data: bytes, filename: "old.txt", declaredMIMEType: "text/plain")
        await #expect(throws: InjectedAttachmentFailure.self) { try await interrupted.abort(old) }
        let (_, _, initial) = try fixture(at: sandbox, now: start)
        let expired = try await initial.stage(data: bytes, filename: "expired.txt", declaredMIMEType: "text/plain")
        // An upload from the schema before owner tracking retains TTL cleanup.
        try setUploadOwner(at: sandbox, token: expired.id, pid: 0)
        let (store, repository, recovered) = try fixture(at: sandbox, now: start.addingTimeInterval(61), grace: 0)
        let current = try await recovered.stage(data: bytes, filename: "current.txt", declaredMIMEType: "text/plain")
        _ = try await recovered.reconcile()
        _ = try await recovered.collectGarbage()
        #expect(try await repository.upload(token: expired.id) == nil)
        #expect(try await repository.upload(token: current.id) != nil)
        #expect(try await store.data(for: current.metadata) == bytes)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await recovered.commit(current, to: owner)
        #expect(try await recovered.data(for: current.metadata, owner: owner) == bytes)
    }

    @Test func concurrentStagingAndMaintenanceKeepEveryUploadCommittable() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 37_000), grace: 0)
        let uploads = try await withThrowingTaskGroup(of: StagedAttachment?.self) { group in
            for index in 0..<30 {
                group.addTask {
                    try await lifecycle.stage(data: Data("draft \(index)".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
                }
                group.addTask {
                    _ = try await lifecycle.reconcile()
                    _ = try await lifecycle.collectGarbage()
                    return nil
                }
            }
            var result: [StagedAttachment] = []
            for try await upload in group { if let upload { result.append(upload) } }
            return result
        }
        #expect(uploads.count == 30)
        let expected = Dictionary(uniqueKeysWithValues: (0..<30).map { index in
            let bytes = Data("draft \(index)".utf8)
            return (digest(bytes), bytes)
        })
        for upload in uploads {
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            _ = try await lifecycle.commit(upload, to: owner)
            #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == expected[upload.metadata.id])
        }
    }

    @Test func independentLifecyclesCannotReconcileAnInProgressUpload() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 37_500)
        let (store, repository, _) = try fixture(at: sandbox, now: now, grace: 0)
        let (_, _, maintenance) = try fixture(at: sandbox, now: now, grace: 0)
        let gate = AttachmentTransitionGate()
        let writer = AttachmentLifecycle(store: store, references: repository,
            configuration: .init(quarantineGracePeriod: 0, stagedUploadLifetime: 60), clock: { now },
            faultInjector: { point in
                if point == .afterBlobWriteBeforeUploadIndex {
                    gate.entered.signal()
                    gate.proceed.wait()
                }
            })
        let bytes = Data("cross-instance draft".utf8)
        let stage = Task.detached {
            try await writer.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        }
        let entered = await waitForAttachmentSignal(gate.entered, seconds: 5)
        guard entered else {
            gate.proceed.signal()
            _ = try? await stage.value
            Issue.record("The staged write did not reach the transition gate")
            return
        }
        let cleanup = Task.detached {
            defer { gate.maintenanceFinished.signal() }
            _ = try await maintenance.reconcile()
            _ = try await maintenance.collectGarbage()
        }
        let finishedWhileWriteWasPaused = await waitForAttachmentSignal(gate.maintenanceFinished, seconds: 0.5)
        gate.proceed.signal()
        let upload = try await stage.value
        try await cleanup.value
        #expect(!finishedWhileWriteWasPaused)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await writer.commit(upload, to: owner)
        #expect(try await writer.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test(arguments: ["release", "terminate", "timeout"])
    func anotherProcessHoldsTheSameDirectoryLock(mode: String) async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "attachments")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = sandbox.appending(path: "process-has-lock")
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", root.appending(path: ".lifecycle.lock").path, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: marker.path) else {
            Issue.record("The child process did not acquire its lock")
            return
        }
        let (store, repository, _) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 37_600))
        let lifecycle = AttachmentLifecycle(store: store, references: repository,
            configuration: .init(coordinationTimeout: mode == "timeout" ? 0.5 : 5))
        let done = DispatchSemaphore(value: 0)
        let bytes = Data("external lock".utf8)
        let stage = Task.detached {
            defer { done.signal() }
            return try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        }
        let completedBeforeRelease = await waitForAttachmentSignal(done, seconds: mode == "timeout" ? 1.5 : 0.5)
        if mode == "timeout" {
            #expect(completedBeforeRelease)
            switch await stage.result {
            case .success: Issue.record("Lock timeout must not stage an upload")
            case .failure(let error):
                let failure = error as NSError
                #expect(failure.domain == NSPOSIXErrorDomain && failure.code == Int(ETIMEDOUT))
            }
            #expect(try await repository.uploads().isEmpty)
            #expect(try await store.inventory().active.isEmpty)
        } else {
            #expect(!completedBeforeRelease)
        }
        if mode == "terminate" { process.terminate() }
        else { try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8)) }
        let upload: StagedAttachment
        if mode == "timeout" {
            upload = try await lifecycle.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        } else { upload = try await stage.value }
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(upload, to: owner)
        #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test(arguments: ["symlink", "hardlink", "directory", "fifo"])
    func unsafeDirectoryLockFailsClosedAndDoesNotPoisonTheLifecycle(mode: String) async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "attachments")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = sandbox.appending(path: "outside.txt")
        try Data("unchanged".utf8).write(to: target)
        let lock = root.appending(path: ".lifecycle.lock")
        switch mode {
        case "symlink": try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        case "hardlink": try FileManager.default.linkItem(at: target, to: lock)
        case "directory": try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        case "fifo": #expect(mkfifo(lock.path, S_IRUSR | S_IWUSR) == 0)
        default: Issue.record("Unknown lock fixture"); return
        }
        let (_, _, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 37_700))
        await #expect(throws: (any Error).self) {
            _ = try await lifecycle.stage(data: Data("draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        }
        #expect(try Data(contentsOf: target) == Data("unchanged".utf8))
        try FileManager.default.removeItem(at: lock)
        let upload = try await lifecycle.stage(data: Data("draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(upload, to: owner)
        #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == Data("draft".utf8))
    }

    @Test func liveDraftUploadSurvivesExpiryAndAnotherInstanceReconciliation() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 37_900)
        let (_, _, initial) = try fixture(at: sandbox, now: start, grace: 0)
        let bytes = Data("Long-lived draft".utf8)
        let upload = try await initial.stage(data: bytes, filename: "draft.txt", declaredMIMEType: "text/plain")
        let (store, repository, maintenance) = try fixture(at: sandbox, now: start.addingTimeInterval(61), grace: 0)
        _ = try await maintenance.reconcile()
        _ = try await maintenance.collectGarbage()
        #expect(try await repository.upload(token: upload.id) != nil)
        #expect(try await store.data(for: upload.metadata) == bytes)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await initial.commit(upload, to: owner)
        #expect(try await initial.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test func legacyUploadIndexMigratesWithoutLosingTheStagedEntry() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 37_950)
        let (_, _, initial) = try fixture(at: sandbox, now: start, grace: 0)
        let upload = try await initial.stage(data: Data("legacy draft".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        var handle: OpaquePointer?
        guard sqlite3_open(sandbox.appending(path: "attachments.sqlite").path, &handle) == SQLITE_OK,
              let handle else { throw CocoaError(.fileWriteUnknown) }
        let result = sqlite3_exec(handle, "ALTER TABLE attachment_uploads DROP COLUMN owner_process_id", nil, nil, nil)
        sqlite3_close(handle)
        try #require(result == SQLITE_OK)
        let (store, repository, recovered) = try fixture(at: sandbox, now: start.addingTimeInterval(61), grace: 0)
        let restored = try #require(try await repository.upload(token: upload.id))
        #expect(restored.metadata.id == upload.metadata.id)
        #expect(restored.ownerProcessID == nil)
        _ = try await recovered.reconcile()
        _ = try await recovered.collectGarbage()
        #expect(try await repository.upload(token: upload.id) == nil)
        #expect(!(try await store.containsActive(id: upload.metadata.id)))
    }

    @Test func expiredUploadStillBecomesEligibleForCollection() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 38_000)
        let (_, _, initial) = try fixture(at: sandbox, now: start, grace: 0)
        let upload = try await initial.stage(data: Data("expired".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        try setUploadOwner(at: sandbox, token: upload.id, pid: 0)
        let (store, repository, recovered) = try fixture(at: sandbox, now: start.addingTimeInterval(61), grace: 0)
        _ = try await recovered.reconcile()
        _ = try await recovered.collectGarbage()
        #expect(try await repository.upload(token: upload.id) == nil)
        #expect(!(try await store.containsActive(id: upload.metadata.id)))
        #expect(!(try await store.containsQuarantined(id: upload.metadata.id)))
    }

    @Test func expiredUploadIsCollectedAfterItsOwnerProcessExits() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 38_500)
        let (_, _, initial) = try fixture(at: sandbox, now: start, grace: 0)
        let upload = try await initial.stage(data: Data("child owner".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        try setUploadOwner(at: sandbox, token: upload.id, pid: child.processIdentifier)
        let (store, repository, maintenance) = try fixture(at: sandbox, now: start.addingTimeInterval(61), grace: 0)
        _ = try await maintenance.reconcile()
        _ = try await maintenance.collectGarbage()
        #expect(try await repository.upload(token: upload.id) != nil)
        #expect(try await store.containsActive(id: upload.metadata.id))
        child.terminate()
        try #require(await waitForAttachmentOwnerExit(child.processIdentifier))
        _ = try await maintenance.reconcile()
        _ = try await maintenance.collectGarbage()
        #expect(try await repository.upload(token: upload.id) == nil)
        #expect(!(try await store.containsActive(id: upload.metadata.id)))
        #expect(!(try await store.containsQuarantined(id: upload.metadata.id)))
    }

    @Test func cancelledTaskCanStillCleanUpAttachments() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 39_000))
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let committed = try await lifecycle.stage(data: Data("committed".utf8), filename: "a.txt", declaredMIMEType: "text/plain")
        _ = try await lifecycle.commit(committed, to: owner)
        let pending = try await lifecycle.stage(data: Data("pending".utf8), filename: "b.txt", declaredMIMEType: "text/plain")
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await lifecycle.removeReferences(owner: owner)
            try await lifecycle.abort(pending)
        }.value
        #expect(!(try await repository.isReferenced(blobID: committed.metadata.id, owner: owner)))
        #expect(try await repository.upload(token: pending.id) == nil)
        #expect(try await store.containsQuarantined(id: committed.metadata.id))
        #expect(try await store.containsQuarantined(id: pending.metadata.id))
    }

    @Test func copyingAdmittedBytesAndMaintenancePreserveReferences() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (_, repository, lifecycle) = try fixture(at: sandbox, now: Date(timeIntervalSince1970: 39_500), grace: 0)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let values = (0..<30).map { index in
            let bytes = Data("copied \(index)".utf8)
            let metadata = AttachmentMetadata(id: digest(bytes), filename: "copy.txt", mimeType: "text/plain",
                byteCount: Int64(bytes.count), kind: .document)
            return (metadata, bytes)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (metadata, bytes) in values {
                group.addTask { try await lifecycle.addReference(metadata, data: bytes, owner: owner) }
                group.addTask {
                    _ = try await lifecycle.reconcile()
                    _ = try await lifecycle.collectGarbage()
                }
            }
            try await group.waitForAll()
        }
        for (metadata, bytes) in values {
            #expect(try await repository.isReferenced(blobID: metadata.id, owner: owner))
            #expect(try await lifecycle.data(for: metadata, owner: owner) == bytes)
        }
        let (metadata, _) = try #require(values.first)
        await #expect(throws: AttachmentStoreError.self) {
            try await lifecycle.addReference(metadata, data: Data("wrong bytes".utf8), owner: owner)
        }
        #expect(try await lifecycle.data(for: metadata, owner: owner) == values[0].1)
    }

    @Test func reconcileFinishesAbortAndRestoresReferenceAfterDatabaseFileCrashes() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 40_000)
        let (_, _, normal) = try fixture(at: sandbox, now: now)
        let upload = try await normal.stage(data: Data("recover".utf8), filename: "r.txt", declaredMIMEType: "text/plain")

        let (_, repository, abortCrash) = try fixture(at: sandbox, now: now, fault: .afterAbortDatabase)
        await #expect(throws: InjectedAttachmentFailure.self) { try await abortCrash.abort(upload) }
        #expect(try await repository.blob(id: upload.metadata.id)?.state == .quarantinePending)

        let (store, _, recovered) = try fixture(at: sandbox, now: now)
        _ = try await recovered.reconcile()
        #expect(try await store.containsQuarantined(id: upload.metadata.id))

        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let (_, _, restoreCrash) = try fixture(at: sandbox, now: now, fault: .afterCommitDatabase)
        await #expect(throws: InjectedAttachmentFailure.self) {
            try await restoreCrash.addReference(upload.metadata, owner: owner)
        }
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        _ = try await recovered.reconcile()
        #expect(try await store.containsActive(id: upload.metadata.id))
        #expect(try await recovered.data(for: upload.metadata, owner: owner) == Data("recover".utf8))
    }

    @Test func graceGarbageCollectionRecoversAfterFileDeleteBeforeDatabaseDelete() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let start = Date(timeIntervalSince1970: 50_000)
        let (_, _, initial) = try fixture(at: sandbox, now: start, grace: 10)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let upload = try await initial.stage(data: Data("garbage".utf8), filename: "g.txt", declaredMIMEType: "text/plain")
        _ = try await initial.commit(upload, to: owner)
        try await initial.removeReference(blobID: upload.metadata.id, owner: owner)

        let (_, repository, crashingGC) = try fixture(at: sandbox, now: start.addingTimeInterval(11), grace: 10, fault: .afterGarbageCollectionFileDelete)
        await #expect(throws: InjectedAttachmentFailure.self) { _ = try await crashingGC.collectGarbage() }
        #expect(try await repository.blob(id: upload.metadata.id) != nil)

        let (_, _, recovered) = try fixture(at: sandbox, now: start.addingTimeInterval(11), grace: 10)
        let report = try await recovered.reconcile()
        #expect(report.removedMissingRecords == 1)
        #expect(try await repository.blob(id: upload.metadata.id) == nil)
    }

    @Test func quotaHookRunsBeforeBytesAreWrittenAndCASStillDeduplicates() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, repository, _) = try fixture(at: sandbox, now: .init(timeIntervalSince1970: 60_000))
        let rejecting = AttachmentLifecycle(
            store: store,
            references: repository,
            configuration: .init(quotaCheck: { _, requested in if requested > 3 { throw InjectedAttachmentFailure.crash } }),
            clock: { Date(timeIntervalSince1970: 60_000) }
        )
        await #expect(throws: InjectedAttachmentFailure.self) {
            _ = try await rejecting.stage(data: Data("four".utf8), filename: "q.txt", declaredMIMEType: "text/plain")
        }
        #expect(!(try await store.containsActive(id: digest(Data("four".utf8)))))

        let (_, _, normal) = try fixture(at: sandbox, now: .init(timeIntervalSince1970: 60_000))
        let first = try await normal.stage(data: Data("same".utf8), filename: "a.txt", declaredMIMEType: "text/plain")
        let second = try await normal.stage(data: Data("same".utf8), filename: "b.txt", declaredMIMEType: "text/plain")
        #expect(first.metadata.id == second.metadata.id)
        let inventory = try await store.inventory()
        #expect(inventory.active.count == 1)
    }

    @Test func internalCASDestinationSymlinkIsRejected() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data("link-target".utf8)
        let id = digest(bytes)
        let target = sandbox.appending(path: "outside")
        try bytes.write(to: target)
        let prefix = sandbox.appending(path: "attachments").appending(path: String(id.prefix(2)))
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: prefix.appending(path: id), withDestinationURL: target)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments"))
        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.ingest(data: bytes, filename: "safe.txt", declaredMIMEType: "text/plain")
        }
    }

    private func makeSandbox() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
