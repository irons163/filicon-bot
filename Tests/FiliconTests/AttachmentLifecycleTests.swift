import CryptoKit
import Darwin
import Foundation
import Testing
import FiliconAppServices
import FiliconDomain
import FiliconPersistence

private enum InjectedAttachmentFailure: Error { case crash }

private final class AttachmentFaultHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private let point: AttachmentLifecycleFaultPoint
    private var entered = false, released = false
    init(_ point: AttachmentLifecycleFaultPoint) { self.point = point }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        guard point == self.point else { return }
        let shouldWait = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private final class GarbageCollectionPreDeleteHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var entered = false, released = false
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        guard point == .beforeGarbageCollectionFileDelete else { return }
        let shouldWait = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private final class GarbageCollectionDeleteHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var entered = false, released = false
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        guard point == .afterGarbageCollectionFileDelete else { return }
        let shouldWait = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private final class AttachmentReplayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date) { self.date = date }
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}

private final class ReferenceCommitHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var entered = false, released = false
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        guard point == .afterCommitDatabase else { return }
        let shouldWait = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private final class UnindexedAdoptionHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private var entered = false, released = false
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        guard point == .afterUnindexedBlobRecord else { return }
        let shouldWait = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private final class QuarantineRestoreHold: @unchecked Sendable {
    private let lock = NSLock()
    private let quarantine = DispatchSemaphore(value: 0), restore = DispatchSemaphore(value: 0)
    private var enteredQuarantine = false, enteredRestore = false
    private var releasedQuarantine = false, releasedRestore = false
    var hasQuarantined: Bool { lock.withLock { enteredQuarantine } }
    var hasRestored: Bool { lock.withLock { enteredRestore } }
    func releaseQuarantine() { lock.withLock { if !releasedQuarantine { releasedQuarantine = true; quarantine.signal() } } }
    func releaseRestore() { lock.withLock { if !releasedRestore { releasedRestore = true; restore.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) {
        lock.lock()
        if point == .afterQuarantineFileMove, !enteredQuarantine {
            enteredQuarantine = true; lock.unlock()
            #expect(quarantine.wait(timeout: .now() + 10) == .success)
        } else if point == .afterRestoreFileMove, !enteredRestore {
            enteredRestore = true; lock.unlock()
            #expect(restore.wait(timeout: .now() + 10) == .success)
        } else { lock.unlock() }
    }
}

@Suite("Attachment lifecycle and reference index")
struct AttachmentLifecycleTests {
    @Test(arguments: [AttachmentStoreFaultPoint.afterSourceChunkCopy, .beforeTemporaryInstall],
        ["empty", "unindexed", "staged", "owned", "quarantined"].flatMap { state in ["rewrite", "truncate"].map { (state, $0) } })
    func changedSourceStagePreservesExistingAuthority(point: AttachmentStoreFaultPoint, scenario: (String, String)) async throws {
        let (state, mutation) = scenario
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), root = sandbox.appending(path: "attachments")
        let database = sandbox.appending(path: "attachments.sqlite"), source = sandbox.appending(path: "source.txt")
        let marker = sandbox.appending(path: "mutated"), bytes = Data(repeating: 42, count: 256 * 1_024 + 1)
        try bytes.write(to: source)
        let store = AttachmentStore(rootURL: root), references = try AttachmentReferenceRepository(databaseURL: database)
        let normal = AttachmentLifecycle(store: store, references: references, clock: { now })
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "existing.txt"), id = digest(bytes)
        let existingMetadata = try AttachmentStore.publicationMetadata(for: prepared, createdAt: now)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        if state == "unindexed" { _ = try await store.ingest(prepared: prepared, createdAt: now) }
        else if state != "empty" {
            let upload = try await normal.stage(prepared: prepared)
            if state == "owned" { _ = try await normal.commit(upload, to: owner) }
            else if state == "quarantined" { try await normal.abort(upload) }
        }
        let beforeBlobs = try await references.blobs(), beforeUploads = try await references.uploads()
        let beforeUsage = try await references.usage(), beforeInventory = try await store.inventory()
        let changing = AttachmentStore(rootURL: root, faultInjector: { event in
            guard event == point, !FileManager.default.fileExists(atPath: marker.path) else { return }
            try Data().write(to: marker)
            let writer = try FileHandle(forWritingTo: source); defer { try? writer.close() }
            if mutation == "truncate" { try writer.truncate(atOffset: UInt64(bytes.count / 2)) }
            else { try writer.write(contentsOf: Data(repeating: 43, count: bytes.count)) }
            try writer.synchronize()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: source.path)
        })
        let incoming = AttachmentLifecycle(store: changing, references: references, clock: { now })
        var unexpected: StagedAttachment?
        do { unexpected = try await incoming.stage(fileURL: source); Issue.record("Changed source registered an upload") }
        catch { #expect(error as? AttachmentStoreError == .sourceChanged(filename: "source.txt")) }
        let reopened = try AttachmentReferenceRepository(databaseURL: database)
        #expect(try await reopened.blobs() == beforeBlobs)
        #expect(try await reopened.uploads() == beforeUploads)
        #expect(try await reopened.usage() == beforeUsage)
        #expect(try await reopened.referenceCount(blobID: id) == (state == "owned" ? 1 : 0))
        #expect(try await store.inventory() == beforeInventory)
        if state == "owned" { #expect(try await normal.data(for: existingMetadata, owner: owner) == bytes) }
        if let unexpected { try await normal.abort(unexpected) }
        try bytes.write(to: source, options: .atomic)
        let recovered = AttachmentLifecycle(store: store, references: reopened, clock: { now })
        let retry = try await recovered.stage(fileURL: source), newOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await recovered.commit(retry, to: newOwner)
        #expect(try await recovered.data(for: retry.metadata, owner: newOwner) == bytes)
        #expect(try await reopened.uploads() == beforeUploads)
        #expect(try await reopened.referenceCount(blobID: id) == (state == "owned" ? 2 : 1))
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["present", "missing", "root-link"])
    func temporaryReconciliationPreservesOutsideFilesAndCountsUnlinks(replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), root = sandbox.appending(path: "attachments")
        let (initialStore, references, initial) = try fixture(at: sandbox, now: now)
        let upload = try await initial.stage(prepared: PreparedAgentPublicationFile(bytes: Data("Keep the indexed attachment".utf8), filename: "keep.txt"))
        try await initial.abort(upload)
        let before = try await references.blob(id: upload.metadata.id), usage = try await references.usage()
        let name = ".ingest-publication-stale", temporary = root.appending(path: name)
        let outside = sandbox.appending(path: "outside"), retained = sandbox.appending(path: "retained")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let protected = outside.appending(path: name), bytes = Data("Never delete through a substituted root".utf8)
        try bytes.write(to: temporary); try bytes.write(to: protected)
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == .beforeTemporaryFileOpen else { return }
            if replacement == "missing" { try FileManager.default.removeItem(at: temporary) }
            else if replacement == "root-link" {
                try FileManager.default.moveItem(at: root, to: retained)
                try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside)
            }
        })
        let maintenance = AttachmentLifecycle(store: store, references: references, clock: { now })
        do {
            let report = try await maintenance.reconcile()
            #expect(replacement != "root-link")
            #expect(report.removedTemporaryFiles == (replacement == "present" ? 1 : 0))
        } catch {
            #expect(replacement == "root-link")
            #expect(error as? AttachmentStoreError == .corrupt("unsafe-temporary-path"))
        }
        #expect((try? Data(contentsOf: protected)) == bytes)
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.blob(id: upload.metadata.id) == before)
        #expect(try await reopened.usage() == usage)
        if replacement == "root-link" {
            #expect((try? Data(contentsOf: retained.appending(path: name))) == bytes)
            try FileManager.default.removeItem(at: root)
            try FileManager.default.moveItem(at: retained, to: root)
        }
        let recovered = AttachmentLifecycle(store: initialStore, references: reopened, clock: { now })
        #expect(try await recovered.reconcile().removedTemporaryFiles == (replacement == "root-link" ? 1 : 0))
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        try await recovered.addReference(upload.metadata, owner: owner)
        #expect(try await recovered.data(for: upload.metadata, owner: owner) == Data("Keep the indexed attachment".utf8))
    }

    @Test(arguments: ["data", "file", "prepared"])
    func missingRetirementCoordinatesConcurrentAdmission(entry: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = AttachmentFaultHold(.afterMissingBlobValidation)
        let written = AttachmentFaultHold(.afterBlobWriteBeforeUploadIndex), admitted = AttachmentFaultHold(.afterUploadIndex)
        defer { hold.release(); written.release(); admitted.release() }
        written.release(); admitted.release()
        let root = sandbox.appending(path: "attachments"), database = sandbox.appending(path: "attachments.sqlite")
        let store = AttachmentStore(rootURL: root), references = try AttachmentReferenceRepository(databaseURL: database)
        let initial = AttachmentLifecycle(store: store, references: references, clock: { now })
        let bytes = Data("A later stage must wait for missing-index retirement to commit".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "recover.txt")
        let upload = try await initial.stage(prepared: prepared)
        try await initial.abort(upload)
        let original = try await references.blob(id: upload.metadata.id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        try FileManager.default.removeItem(at: quarantine)
        let peerReferences = try AttachmentReferenceRepository(databaseURL: database)
        let observer = try AttachmentReferenceRepository(databaseURL: database)
        let peerTime = now.addingTimeInterval(30)
        let peer = AttachmentLifecycle(store: store, references: peerReferences, clock: { peerTime }, faultInjector: {
            written.inject($0); admitted.inject($0)
        })
        let source = sandbox.appending(path: "recover.txt"); try bytes.write(to: source)
        let maintenance = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: { hold.inject($0) })
        let cleanup = Task { try await maintenance.reconcile() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        let incoming = Task {
            let staged: StagedAttachment
            if entry == "data" { staged = try await peer.stage(data: bytes, filename: "recover.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { staged = try await peer.stage(fileURL: source, declaredMIMEType: "text/plain") }
            else { staged = try await peer.stage(prepared: prepared) }
            try await peer.abort(staged)
        }
        while !written.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(written.hasEntered)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!admitted.hasEntered)
        #expect(try await observer.blob(id: upload.metadata.id) == original)
        #expect(try await observer.uploads().isEmpty)
        hold.release()
        #expect(try await cleanup.value.removedMissingRecords == 1)
        try await incoming.value
        #expect(admitted.hasEntered)
        #expect(try await observer.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await observer.blob(id: upload.metadata.id)?.quarantineAt == peerTime)
        #expect(try await observer.usage().quarantinedBytes == bytes.count)
        #expect(try Data(contentsOf: quarantine) == bytes)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        try await peer.addReference(upload.metadata, owner: owner)
        #expect(try await peer.data(for: upload.metadata, owner: owner) == bytes)
    }

    @Test(arguments: [false, true],
        ["missing", "active", "quarantine", "renewed-quarantine", "upload", "reference", "retired", "access-denied", "root-link", "blob-link", "directory"])
    func missingInventoryCannotRetireRecoveredAttachment(separateRepository: Bool, replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = AttachmentFaultHold(.beforeMissingBlobRetirement)
        defer { hold.release() }
        let parent = sandbox.appending(path: "parent"), root = parent.appending(path: "attachments")
        let store = AttachmentStore(rootURL: root), database = sandbox.appending(path: "attachments.sqlite")
        let references = try AttachmentReferenceRepository(databaseURL: database)
        let initial = AttachmentLifecycle(store: store, references: references,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { now })
        let bytes = Data("A stale empty inventory must not erase recovered bytes or their deadline".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "recover.txt")
        let upload = try await initial.stage(prepared: prepared)
        try await initial.abort(upload)
        let original = try #require(try await references.blob(id: upload.metadata.id))
        let active = root.appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        try FileManager.default.removeItem(at: quarantine)
        let maintenanceReferences = separateRepository ? try AttachmentReferenceRepository(databaseURL: database) : references
        let maintenance = AttachmentLifecycle(store: store, references: maintenanceReferences,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { now }, faultInjector: { hold.inject($0) })
        let task = Task { try await maintenance.reconcile() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        let replacementTime = now.addingTimeInterval(30)
        let normal = AttachmentLifecycle(store: store, references: references,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { replacementTime })
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        var staged: StagedAttachment?
        let outside = sandbox.appending(path: "outside"), retained = sandbox.appending(path: "retained")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideBlob = outside.appending(path: upload.metadata.id)
        try bytes.write(to: outsideBlob)
        defer { chmod(parent.path, 0o700) }
        if replacement == "active" { _ = try await store.ingest(prepared: prepared, createdAt: replacementTime) }
        else if replacement == "quarantine" { try bytes.write(to: quarantine) }
        else if ["renewed-quarantine", "upload", "reference"].contains(replacement) {
            let incoming = try await normal.stage(prepared: prepared)
            if replacement == "renewed-quarantine" { try await normal.abort(incoming) }
            else if replacement == "reference" { _ = try await normal.commit(incoming, to: owner) }
            else { staged = incoming }
        } else if replacement == "retired" { try await references.deleteBlobRecord(id: upload.metadata.id) }
        else if replacement == "access-denied" { try #require(chmod(parent.path, 0) == 0) }
        else if replacement == "root-link" {
            try FileManager.default.moveItem(at: root, to: retained)
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: retained)
        } else if replacement == "blob-link" { try FileManager.default.createSymbolicLink(at: quarantine, withDestinationURL: outsideBlob) }
        else if replacement == "directory" { try FileManager.default.createDirectory(at: quarantine, withIntermediateDirectories: false) }
        let before = try await references.blob(id: upload.metadata.id), usage = try await references.usage()
        hold.release()
        let rejects = ["access-denied", "root-link", "blob-link", "directory"].contains(replacement)
        do {
            let report = try await task.value
            #expect(!rejects)
            #expect(report.removedMissingRecords == (replacement == "missing" ? 1 : 0))
        } catch {
            #expect(rejects)
            if replacement == "access-denied" { #expect((error as? POSIXError)?.code == .EACCES) }
            else { #expect(error as? AttachmentStoreError == .corrupt(upload.metadata.id)) }
        }
        let reopened = try AttachmentReferenceRepository(databaseURL: database)
        if replacement == "missing" || replacement == "retired" {
            #expect(try await reopened.blob(id: upload.metadata.id) == nil)
        } else {
            #expect(try await reopened.blob(id: upload.metadata.id) == before)
            #expect(try await reopened.usage() == usage)
        }
        #expect(try Data(contentsOf: outsideBlob) == bytes)
        if replacement == "access-denied" { try #require(chmod(parent.path, 0o700) == 0) }
        else if replacement == "root-link" {
            try FileManager.default.removeItem(at: root)
            try FileManager.default.moveItem(at: retained, to: root)
        } else if replacement == "blob-link" || replacement == "directory" { try FileManager.default.removeItem(at: quarantine) }
        if rejects { try bytes.write(to: quarantine) }
        let recovered = AttachmentLifecycle(store: store, references: reopened,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { replacementTime })
        if replacement == "upload", let staged { _ = try await recovered.commit(staged, to: owner) }
        else if replacement != "missing" && replacement != "retired" && replacement != "reference" {
            try await recovered.addReference(upload.metadata, owner: owner)
        }
        if replacement != "missing" && replacement != "retired" {
            #expect(try await recovered.data(for: upload.metadata, owner: owner) == bytes)
            #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
        }
        if replacement == "renewed-quarantine" { #expect(before?.quarantineAt == replacementTime) }
        else if replacement != "reference" && replacement != "retired" { #expect(before?.quarantineAt == original.quarantineAt) }
    }

    @Test func reconciliationDoesNotRetireAnInaccessibleQuarantinedBlob() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let parent = sandbox.appending(path: "parent"), root = parent.appending(path: "attachments")
        let store = AttachmentStore(rootURL: root)
        let references = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        let lifecycle = AttachmentLifecycle(store: store, references: references,
            configuration: .init(quarantineGracePeriod: 60), clock: { now })
        let bytes = Data("An inaccessible CAS must not be reconciled as an empty store".utf8)
        let upload = try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"))
        try await lifecycle.abort(upload)
        let before = try #require(try await references.blob(id: upload.metadata.id)), usage = try await references.usage()
        defer { chmod(parent.path, 0o700) }
        try #require(chmod(parent.path, 0) == 0)
        do {
            _ = try await lifecycle.reconcile()
            Issue.record("Reconciliation accepted an inaccessible CAS as empty")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.blob(id: upload.metadata.id)?.state == before.state)
        #expect(try await reopened.blob(id: upload.metadata.id)?.quarantineAt == before.quarantineAt)
        #expect(try await reopened.usage() == usage)
        try #require(chmod(parent.path, 0o700) == 0)
        let recovered = AttachmentLifecycle(store: store, references: reopened,
            configuration: .init(quarantineGracePeriod: 60), clock: { now })
        #expect(try await recovered.reconcile().removedMissingRecords == 0)
        #expect(try await reopened.blob(id: upload.metadata.id)?.quarantineAt == before.quarantineAt)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        try await recovered.addReference(upload.metadata, owner: owner)
        #expect(try await recovered.data(for: upload.metadata, owner: owner) == bytes)
        #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
    }

    @Test(arguments: [false, true], ["root", "shard", "blob"])
    func inaccessibleCommitPreservesStagedToken(quarantined: Bool, boundary: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("An access failure must retain the staged snapshot".utf8)
        let upload = try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"))
        if quarantined { try await store.quarantine(id: upload.metadata.id) }
        let retained = try await references.upload(token: upload.id), usage = try await references.usage()
        let target = accessBoundary(in: sandbox, id: upload.metadata.id, quarantined: quarantined, boundary: boundary)
        defer { chmod(target.path, boundary == "blob" ? 0o600 : 0o700) }
        try #require(chmod(target.path, 0) == 0)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        do {
            _ = try await lifecycle.commit(upload, to: owner)
            Issue.record("Commit accepted inaccessible CAS bytes")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.upload(token: upload.id)?.metadata == retained?.metadata)
        #expect(try await reopened.upload(token: upload.id)?.stagedAt == retained?.stagedAt)
        #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await reopened.blob(id: upload.metadata.id) == nil)
        #expect(try await reopened.usage() == usage)
        try #require(chmod(target.path, boundary == "blob" ? 0o600 : 0o700) == 0)
        let recovered = AttachmentLifecycle(store: store, references: reopened, clock: { now })
        #expect(try await recovered.commit(upload, to: owner) == upload.metadata)
        #expect(try await recovered.data(for: upload.metadata, owner: owner) == bytes)
        #expect(try await reopened.upload(token: upload.id) == nil)
        #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
    }

    @Test(arguments: ["data", "file", "prepared"], ["root", "shard", "blob"])
    func inaccessibleStageDoesNotRegisterUpload(entry: String, boundary: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("Admission must report the actual filesystem failure".utf8), id = digest(bytes)
        let source = sandbox.appending(path: "source.txt"); try bytes.write(to: source)
        let target = accessBoundary(in: sandbox, id: id, quarantined: false, boundary: boundary)
        defer { chmod(target.path, boundary == "blob" ? 0o600 : 0o700) }
        let incoming = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: {
            if $0 == .afterBlobWriteBeforeUploadIndex { try #require(chmod(target.path, 0) == 0) }
        })
        do {
            if entry == "data" { _ = try await incoming.stage(data: bytes, filename: "retry.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { _ = try await incoming.stage(fileURL: source, declaredMIMEType: "text/plain") }
            else { _ = try await incoming.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt")) }
            Issue.record("Stage registered inaccessible CAS bytes")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        #expect(try await references.uploads().isEmpty)
        #expect(try await references.blob(id: id) == nil)
        #expect(try await references.referenceCount(blobID: id) == 0)
        try #require(chmod(target.path, boundary == "blob" ? 0o600 : 0o700) == 0)
        let retry = try await lifecycle.stage(data: bytes, filename: "retry.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await lifecycle.commit(retry, to: owner)
        #expect(try await lifecycle.data(for: retry.metadata, owner: owner) == bytes)
        #expect(try await references.referenceCount(blobID: id) == 1)
    }

    @Test(arguments: [false, true], ["root", "shard", "blob"])
    func inaccessibleReferenceDoesNotCreateOwner(quarantined: Bool, boundary: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("An inaccessible reference is retryable without an owner".utf8)
        let metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"), createdAt: now)
        if quarantined { try await store.quarantine(id: metadata.id) }
        let target = accessBoundary(in: sandbox, id: metadata.id, quarantined: quarantined, boundary: boundary)
        defer { chmod(target.path, boundary == "blob" ? 0o600 : 0o700) }
        let incoming = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: {
            if $0 == .afterReferenceFileCheck { try #require(chmod(target.path, 0) == 0) }
        })
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        do {
            try await incoming.addReference(metadata, owner: owner)
            Issue.record("Reference admitted inaccessible CAS bytes")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        #expect(try await references.referenceCount(blobID: metadata.id) == 0)
        #expect(try await references.blob(id: metadata.id) == nil)
        #expect(try await references.uploads().isEmpty)
        try #require(chmod(target.path, boundary == "blob" ? 0o600 : 0o700) == 0)
        try await lifecycle.addReference(metadata, owner: owner)
        #expect(try await lifecycle.data(for: metadata, owner: owner) == bytes)
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
    }

    @Test(arguments: ["quarantine", "restore"], [false, true])
    func inaccessibleTransferPreservesRecoveryBytes(operation: String, blockDestination: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, _, _) = try fixture(at: sandbox, now: .init(timeIntervalSince1970: 10_000))
        let bytes = Data("Do not delete a duplicate when its peer cannot be checked".utf8)
        let metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"), createdAt: .now)
        let active = accessBoundary(in: sandbox, id: metadata.id, quarantined: false, boundary: "blob")
        let quarantine = accessBoundary(in: sandbox, id: metadata.id, quarantined: true, boundary: "blob")
        try FileManager.default.createDirectory(at: quarantine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: quarantine)
        // With no destination, the source itself must be read before moving.
        let destination = operation == "quarantine" ? quarantine : active
        let source = operation == "quarantine" ? active : quarantine
        if !blockDestination { try FileManager.default.removeItem(at: destination) }
        let target = blockDestination ? destination : source
        defer { chmod(target.path, 0o600) }
        try #require(chmod(target.path, 0) == 0)
        do {
            if operation == "quarantine" { try await store.quarantine(id: metadata.id) }
            else { try await store.restore(id: metadata.id) }
            Issue.record("Transfer accepted inaccessible CAS bytes")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        try #require(chmod(target.path, 0o600) == 0)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(FileManager.default.fileExists(atPath: destination.path) == blockDestination)
        if blockDestination { #expect(try Data(contentsOf: destination) == bytes) }
        if operation == "quarantine" { try await store.quarantine(id: metadata.id) }
        else { try await store.restore(id: metadata.id) }
        #expect(try Data(contentsOf: destination) == bytes)
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func inaccessibleGarbageCollectionRetainsIndexForRetry() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now, grace: 60)
        let bytes = Data("A denied unlink must not retire the quarantine index".utf8)
        let upload = try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"))
        try await lifecycle.abort(upload)
        let target = accessBoundary(in: sandbox, id: upload.metadata.id, quarantined: true, boundary: "shard")
        defer { chmod(target.path, 0o700) }
        let garbage = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) }, faultInjector: {
                if $0 == .afterGarbageCollectionValidation { try #require(chmod(target.path, 0o500) == 0) }
            })
        let before = try await references.blob(id: upload.metadata.id), usage = try await references.usage()
        do {
            _ = try await garbage.collectGarbage()
            Issue.record("Garbage collection ignored denied unlink")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.blob(id: upload.metadata.id)?.state == before?.state)
        #expect(try await reopened.blob(id: upload.metadata.id)?.quarantineAt == before?.quarantineAt)
        #expect(try await reopened.usage() == usage)
        let blob = target.appending(path: upload.metadata.id)
        #expect(try Data(contentsOf: blob) == bytes)
        try #require(chmod(target.path, 0o700) == 0)
        let recovered = AttachmentLifecycle(store: store, references: reopened, configuration: .init(quarantineGracePeriod: 60), clock: { now.addingTimeInterval(61) })
        #expect(try await recovered.collectGarbage().deleted == 1)
        #expect(try await reopened.blob(id: upload.metadata.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: blob.path))
    }

    private func accessBoundary(in sandbox: URL, id: String, quarantined: Bool, boundary: String) -> URL {
        let root = sandbox.appending(path: "attachments")
        if boundary == "root" { return root }
        let parent = quarantined ? root.appending(path: "quarantine") : root
        let shard = parent.appending(path: String(id.prefix(2)))
        return boundary == "shard" ? shard : shard.appending(path: id)
    }

    @Test(arguments: ["quarantine", "restore"])
    func damagedTransferDestinationPreservesRecoveryIntent(operation: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("Recovery must retain the only verified copy".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "recover.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let active = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        let quarantine = sandbox.appending(path: "attachments/quarantine").appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        if operation == "restore" {
            _ = try await lifecycle.commit(upload, to: owner)
            try await store.quarantine(id: upload.metadata.id)
            try await references.markQuarantined(id: upload.metadata.id, at: now)
        }
        let destination = operation == "quarantine" ? quarantine : active
        let source = operation == "quarantine" ? active : quarantine
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data(repeating: 0xff, count: bytes.count)
        try damaged.write(to: destination)
        await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
            if operation == "quarantine" { try await lifecycle.abort(upload) }
            else { _ = try await lifecycle.reconcile() }
        }
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        let recovered = AttachmentLifecycle(store: store, references: reopened, clock: { now })
        #expect(try await reopened.blob(id: upload.metadata.id)?.state == (operation == "quarantine" ? .quarantinePending : .quarantined))
        #expect(try await reopened.blob(id: upload.metadata.id)?.quarantineAt == now)
        #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == (operation == "quarantine" ? 0 : 1))
        #expect(try await reopened.upload(token: upload.id) == nil)
        #expect((try? Data(contentsOf: source)) == bytes)
        #expect(try Data(contentsOf: destination) == damaged)
        if (try? Data(contentsOf: source)) == bytes {
            await #expect(throws: AttachmentStoreError.corrupt(upload.metadata.id)) {
                if operation == "quarantine" { try await recovered.finishPendingRemovals() }
                else { _ = try await recovered.reconcile() }
            }
            #expect(try Data(contentsOf: source) == bytes)
            try FileManager.default.removeItem(at: destination)
            if operation == "quarantine" {
                try await recovered.finishPendingRemovals()
                #expect(try await reopened.blob(id: upload.metadata.id)?.state == .quarantined)
                try await recovered.addReference(upload.metadata, owner: owner)
            } else { #expect(try await recovered.reconcile().repairedTransitions == 1) }
            #expect(try await recovered.data(for: upload.metadata, owner: owner) == bytes)
            #expect(try await reopened.blob(id: upload.metadata.id)?.state == .active)
            #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
        }
    }

    @Test(arguments: [false, true],
        ["identical", "same-size", "truncated", "missing", "blob-link", "shard-link", "root-link", "fifo", "directory"])
    func commitRejectsChangedStagedBytesWithoutConsumingToken(quarantined: Bool, replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("A failed commit must preserve its exact staged token for retry".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "commit.txt")
        let upload = try await lifecycle.stage(prepared: prepared)
        let recorded = try #require(try await references.upload(token: upload.id))
        let usage = try await references.usage()
        if quarantined { try await store.quarantine(id: upload.metadata.id) }
        try replaceAdmissionCAS(in: sandbox, id: upload.metadata.id, quarantined: quarantined, replacement: replacement, bytes: bytes)
        let outside = sandbox.appending(path: "outside")
        let outsideNames = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        do {
            let saved = try await lifecycle.commit(upload, to: owner)
            if replacement == "identical" {
                #expect(saved == recorded.metadata)
                #expect(try await lifecycle.data(for: saved, owner: owner) == bytes)
            } else { Issue.record("Commit accepted replaced staged bytes: \(quarantined), \(replacement)") }
        } catch {
            #expect(replacement != "identical")
            #expect(error as? AttachmentStoreError == (replacement == "missing" ? .missing(upload.metadata.id) : .corrupt(upload.metadata.id)))
        }
        #expect((try? Data(contentsOf: admissionOutsideBlob(in: sandbox, id: upload.metadata.id, quarantined: quarantined, replacement: replacement))) == bytes)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted() == outsideNames)
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        #expect(try await reopened.isReferenced(blobID: upload.metadata.id, owner: owner) == (replacement == "identical"))
        if replacement == "identical" { #expect(try await reopened.upload(token: upload.id) == nil) }
        else {
            let retained = try await reopened.upload(token: upload.id)
            #expect(retained?.metadata == recorded.metadata)
            #expect(retained?.stagedAt == recorded.stagedAt)
            #expect(try await reopened.blob(id: upload.metadata.id) == nil)
            #expect(try await reopened.usage() == usage)
            if retained != nil {
                let root = sandbox.appending(path: "attachments")
                try FileManager.default.removeItem(at: root)
                let shard = root.appending(path: String(upload.metadata.id.prefix(2)))
                try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
                try bytes.write(to: shard.appending(path: upload.metadata.id), options: .atomic)
                let recovered = AttachmentLifecycle(store: AttachmentStore(rootURL: root), references: reopened, clock: { now })
                #expect(try await recovered.commit(upload, to: owner) == recorded.metadata)
                #expect(try await recovered.data(for: recorded.metadata, owner: owner) == bytes)
                #expect(try await reopened.upload(token: upload.id) == nil)
                #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
            }
        }
    }

    @Test(arguments: ["valid", "corrupt", "missing"], ["other-valid", "invalid-id"])
    func commitValidationUsesPersistedUploadMetadata(content: String, callerHint: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, lifecycle) = try fixture(at: sandbox, now: now)
        let bytes = Data("The token's persisted snapshot is the commit authority".utf8)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "reviewed.txt")
        let upload = try await lifecycle.stage(prepared: prepared)
        let hint: AttachmentMetadata
        if callerHint == "other-valid" {
            hint = try await store.ingest(data: Data("Another valid blob cannot authorize a damaged token".utf8),
                filename: "other.txt", declaredMIMEType: "text/plain")
        } else {
            hint = AttachmentMetadata(id: "not-a-cas-id", filename: "hint.txt", mimeType: "text/plain", byteCount: -1, kind: .document)
        }
        let blob = sandbox.appending(path: "attachments").appending(path: String(upload.metadata.id.prefix(2))).appending(path: upload.metadata.id)
        if content == "missing" { try FileManager.default.removeItem(at: blob) }
        else if content == "corrupt" { try Data(repeating: 0xff, count: bytes.count).write(to: blob, options: .atomic) }
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        do {
            let saved = try await lifecycle.commit(StagedAttachment(id: upload.id, metadata: hint), to: owner)
            if content == "valid" {
                #expect(saved == upload.metadata)
                #expect(try await lifecycle.data(for: saved, owner: owner) == bytes)
            } else { Issue.record("Commit validated caller metadata instead of the persisted token: \(content), \(callerHint)") }
        } catch {
            #expect(content != "valid")
            #expect(error as? AttachmentStoreError == (content == "missing" ? .missing(upload.metadata.id) : .corrupt(upload.metadata.id)))
        }
        #expect(try await references.isReferenced(blobID: hint.id, owner: owner) == false)
        #expect(try await references.isReferenced(blobID: upload.metadata.id, owner: owner) == (content == "valid"))
        if content == "valid" { #expect(try await references.upload(token: upload.id) == nil) }
        else {
            #expect(try await references.upload(token: upload.id)?.metadata == upload.metadata)
            #expect(try await references.blob(id: upload.metadata.id) == nil)
        }
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["identical", "same-size", "truncated", "blob-link", "shard-link", "root-link", "fifo", "directory"])
    func stagedAdmissionChecksReplacedCASContent(entry: String, replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, _) = try fixture(at: sandbox, now: now)
        let bytes = Data("Only the exact CAS content may receive an upload token".utf8), id = digest(bytes)
        let source = sandbox.appending(path: "source.txt"); try bytes.write(to: source)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt")
        let incoming = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: {
            if $0 == .afterBlobWriteBeforeUploadIndex {
                try replaceAdmissionCAS(in: sandbox, id: id, quarantined: false, replacement: replacement, bytes: bytes)
            }
        })
        do {
            let upload: StagedAttachment
            if entry == "file" { upload = try await incoming.stage(fileURL: source, declaredMIMEType: "text/plain") }
            else if entry == "prepared" { upload = try await incoming.stage(prepared: prepared) }
            else { upload = try await incoming.stage(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            if replacement == "identical" {
                #expect(try await references.upload(token: upload.id)?.token == upload.id)
                let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
                _ = try await incoming.commit(upload, to: owner)
                #expect(try await incoming.data(for: upload.metadata, owner: owner) == bytes)
            } else { Issue.record("Staging admitted replacement CAS content: \(entry), \(replacement)") }
        } catch {
            #expect(replacement != "identical")
            #expect(error as? AttachmentStoreError == .corrupt(id))
        }
        if replacement != "identical" {
            #expect(try await references.uploads().isEmpty)
            #expect(try await references.blob(id: id) == nil)
        }
        #expect(try Data(contentsOf: sandbox.appending(path: "replacement-observed")) == bytes)
        #expect(try Data(contentsOf: admissionOutsideBlob(in: sandbox, id: id, quarantined: false, replacement: replacement)) == bytes)
    }

    @Test(arguments: [false, true],
        ["identical", "same-size", "truncated", "blob-link", "shard-link", "root-link", "fifo", "directory"])
    func referenceAdmissionChecksReplacedCASContent(quarantined: Bool, replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, _) = try fixture(at: sandbox, now: now)
        let bytes = Data("A regular CAS file must also match the reference identity".utf8)
        let metadata = try await store.ingest(data: bytes, filename: "reference.txt", declaredMIMEType: "text/plain")
        if quarantined { try await store.quarantine(id: metadata.id) }
        let incoming = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: {
            if $0 == .afterReferenceFileCheck {
                try replaceAdmissionCAS(in: sandbox, id: metadata.id, quarantined: quarantined, replacement: replacement, bytes: bytes)
            }
        })
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        do {
            try await incoming.addReference(metadata, owner: owner)
            if replacement == "identical" { #expect(try await incoming.data(for: metadata, owner: owner) == bytes) }
            else { Issue.record("Reference admission accepted replacement CAS content: \(quarantined), \(replacement)") }
        } catch {
            #expect(replacement != "identical")
            #expect(error as? AttachmentStoreError == .corrupt(metadata.id))
        }
        #expect(try await references.isReferenced(blobID: metadata.id, owner: owner) == (replacement == "identical"))
        if replacement != "identical" { #expect(try await references.blob(id: metadata.id) == nil) }
        #expect(try await references.uploads().isEmpty)
        #expect(try Data(contentsOf: sandbox.appending(path: "replacement-observed")) == bytes)
        #expect(try Data(contentsOf: admissionOutsideBlob(in: sandbox, id: metadata.id, quarantined: quarantined, replacement: replacement)) == bytes)
    }

    @Test(arguments: [0, 256 * 1_024, 256 * 1_024 + 1], [false, true])
    func referenceAdmissionVerifiesReadBoundaries(byteCount: Int, damageTail: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, references, lifecycle) = try fixture(at: sandbox, now: .init(timeIntervalSince1970: 10_000))
        let bytes = Data(repeating: 42, count: byteCount)
        let metadata = try await store.ingest(data: bytes, filename: "boundary.dat", declaredMIMEType: "application/octet-stream")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        if damageTail {
            var replacement = bytes
            if replacement.isEmpty { replacement.append(0xff) }
            else { replacement[replacement.count - 1] ^= 0xff }
            let blob = sandbox.appending(path: "attachments").appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
            try replacement.write(to: blob, options: .atomic)
            await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
                try await lifecycle.addReference(metadata, owner: owner)
            }
            #expect(try await references.blob(id: metadata.id) == nil)
        } else {
            try await lifecycle.addReference(metadata, owner: owner)
            #expect(try await lifecycle.data(for: metadata, owner: owner) == bytes)
        }
        #expect(try await references.isReferenced(blobID: metadata.id, owner: owner) == !damageTail)
    }

    @Test(arguments: [Int64(-1), AttachmentLimits.regularBytes + 1])
    func referenceAdmissionRejectsInvalidMetadataByteCount(byteCount: Int64) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let (store, references, lifecycle) = try fixture(at: sandbox, now: .init(timeIntervalSince1970: 10_000))
        // Video admission permits these bytes; relabeling them as a regular
        // attachment must still obey that attachment's smaller limit.
        let bytes = Data(repeating: 42, count: Int(max(4, byteCount)))
        let stored = try await store.ingest(data: bytes, filename: "source.mp4", declaredMIMEType: "video/mp4")
        let metadata = AttachmentMetadata(id: stored.id, filename: "reference.txt", mimeType: "text/plain",
            byteCount: byteCount, kind: .document)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        await #expect(throws: AttachmentStoreError.corrupt(metadata.id)) {
            try await lifecycle.addReference(metadata, owner: owner)
        }
        #expect(try await references.isReferenced(blobID: metadata.id, owner: owner) == false)
        #expect(try await references.blob(id: metadata.id) == nil)
        #expect(try await store.data(for: stored) == bytes)
    }

    private func admissionOutsideBlob(in sandbox: URL, id: String, quarantined: Bool, replacement: String) -> URL {
        let outside = sandbox.appending(path: "outside")
        if replacement == "shard-link" { return outside.appending(path: id) }
        if replacement == "root-link" {
            return (quarantined ? outside.appending(path: "quarantine") : outside)
                .appending(path: String(id.prefix(2))).appending(path: id)
        }
        return outside.appending(path: "payload")
    }

    private func replaceAdmissionCAS(in sandbox: URL, id: String, quarantined: Bool, replacement: String, bytes: Data) throws {
        let manager = FileManager.default, root = sandbox.appending(path: "attachments")
        let shard = (quarantined ? root.appending(path: "quarantine") : root).appending(path: String(id.prefix(2)))
        let blob = shard.appending(path: id), outside = sandbox.appending(path: "outside")
        let outsideBlob = admissionOutsideBlob(in: sandbox, id: id, quarantined: quarantined, replacement: replacement)
        try manager.createDirectory(at: outsideBlob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: outsideBlob)
        switch replacement {
        case "identical": try bytes.write(to: blob, options: .atomic)
        case "same-size": try Data(repeating: 0xff, count: bytes.count).write(to: blob, options: .atomic)
        case "truncated": try Data(bytes.dropLast()).write(to: blob, options: .atomic)
        case "missing": try manager.removeItem(at: blob)
        case "root-link", "shard-link", "blob-link":
            let path = replacement == "root-link" ? root : replacement == "shard-link" ? shard : blob
            try manager.removeItem(at: path)
            try manager.createSymbolicLink(at: path, withDestinationURL: replacement == "blob-link" ? outsideBlob : outside)
        case "fifo":
            try manager.removeItem(at: blob)
            try #require(mkfifo(blob.path, 0o600) == 0)
        case "directory":
            try manager.removeItem(at: blob)
            try manager.createDirectory(at: blob, withIntermediateDirectories: false)
        default: Issue.record("Unknown replacement: \(replacement)")
        }
        try bytes.write(to: sandbox.appending(path: "replacement-observed"))
    }

    @Test(arguments: [false, true])
    func transactionalGCDoesNotAdmitAReferenceWithDeletedBytes(separateRepository: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let gcHold = AttachmentFaultHold(.afterGarbageCollectionValidation)
        let preflight = AttachmentFaultHold(.afterReferenceFileCheck), committed = ReferenceCommitHold()
        defer { gcHold.release(); preflight.release(); committed.release() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let observer = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite"))
        let admissionReferences: AttachmentReferenceRepository
        if separateRepository { admissionReferences = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "attachments.sqlite")) }
        else { admissionReferences = references }
        let upload = try await initial.stage(data: Data("GC and reference admission must have one order".utf8),
            filename: "ordered.txt", declaredMIMEType: "text/plain")
        try await initial.abort(upload)
        let collector = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) }, faultInjector: { gcHold.inject($0) })
        let collecting = Task { try await collector.collectGarbage() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !gcHold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gcHold.hasEntered)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let incoming = AttachmentLifecycle(store: store, references: admissionReferences, clock: { now.addingTimeInterval(62) },
            faultInjector: { point in preflight.inject(point); committed.inject(point) })
        let adopting = Task { try await incoming.addReference(upload.metadata, owner: owner) }
        while !preflight.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(preflight.hasEntered)
        preflight.release()
        let observationDeadline = ContinuousClock.now + .milliseconds(100)
        while !committed.hasEntered, ContinuousClock.now < observationDeadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!committed.hasEntered)
        #expect(try await observer.referenceCount(blobID: upload.metadata.id) == 0)
        gcHold.release()
        #expect(try await collecting.value.deleted == 1)
        committed.release()
        do {
            try await adopting.value
            Issue.record("Reference admission succeeded after its only bytes were collected")
        } catch { #expect(error as? AttachmentStoreError == .missing(upload.metadata.id)) }
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await references.uploads().isEmpty)
        #expect(try await !store.containsActive(id: upload.metadata.id))
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
    }

    @Test(arguments: ["data", "file", "prepared"], [false, true])
    func stagedAdmissionRevalidatesBytesAfterGC(entry: String, loseBytes: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let gcHold = AttachmentFaultHold(.afterGarbageCollectionValidation)
        let written = AttachmentFaultHold(.afterBlobWriteBeforeUploadIndex)
        defer { gcHold.release(); written.release() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("Staged admission checks the surviving CAS bytes".utf8)
        let first = try await initial.stage(data: bytes, filename: "stage.txt", declaredMIMEType: "text/plain")
        try await initial.abort(first)
        let source = sandbox.appending(path: "source.txt"); try bytes.write(to: source)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt")
        let collector = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) }, faultInjector: { gcHold.inject($0) })
        let collecting = Task { try await collector.collectGarbage() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !gcHold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gcHold.hasEntered)
        let incoming = AttachmentLifecycle(store: store, references: references, clock: { now.addingTimeInterval(62) },
            faultInjector: { written.inject($0) })
        let staging = Task {
            if entry == "file" { return try await incoming.stage(fileURL: source, declaredMIMEType: "text/plain") }
            if entry == "prepared" { return try await incoming.stage(prepared: prepared) }
            return try await incoming.stage(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain")
        }
        while !written.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(written.hasEntered)
        #expect(try await store.data(for: first.metadata) == bytes)
        if loseBytes { try await store.quarantine(id: first.metadata.id) }
        gcHold.release()
        #expect(try await collecting.value.deleted == 1)
        written.release()
        if loseBytes {
            do {
                _ = try await staging.value
                Issue.record("Staging admitted a token without any surviving CAS bytes")
            } catch { #expect(error as? AttachmentStoreError == .missing(first.metadata.id)) }
            #expect(try await references.uploads().isEmpty)
            #expect(try await references.blob(id: first.metadata.id) == nil)
            #expect(try await !store.containsActive(id: first.metadata.id))
            #expect(try await !store.containsQuarantined(id: first.metadata.id))
        } else {
            let upload = try await staging.value
            #expect(try await references.upload(token: upload.id)?.token == upload.id)
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            _ = try await incoming.commit(upload, to: owner)
            #expect(try await incoming.data(for: upload.metadata, owner: owner) == bytes)
            try await incoming.removeReference(blobID: upload.metadata.id, owner: owner)
        }
    }

    @Test(arguments: ["none", "upload", "reference", "pending", "quarantined", "retired"])
    func staleGarbageCollectionChecksCurrentOwnersBeforeDeletingBytes(replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = GarbageCollectionPreDeleteHold()
        let referenceHold = ReferenceCommitHold()
        defer { hold.release(); referenceHold.release() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("The final GC check must protect current quarantine bytes".utf8)
        let first = try await initial.stage(data: bytes, filename: "before-delete.txt", declaredMIMEType: "text/plain")
        try await initial.abort(first)
        let collector = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) }, faultInjector: { hold.inject($0) })
        let collecting = Task { try await collector.collectGarbage() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        #expect(try await store.containsQuarantined(id: first.metadata.id))
        let renewedAt = now.addingTimeInterval(62)
        let renewed = AttachmentLifecycle(store: store, references: references, clock: { renewedAt })
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        var upload: StagedAttachment?
        var adopting: Task<Void, Error>?
        if replacement == "reference" {
            let delayed = AttachmentLifecycle(store: store, references: references, clock: { renewedAt },
                faultInjector: { referenceHold.inject($0) })
            adopting = Task { try await delayed.addReference(first.metadata, owner: owner) }
            while !referenceHold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(referenceHold.hasEntered)
            #expect(try await references.isReferenced(blobID: first.metadata.id, owner: owner))
            #expect(try await !store.containsActive(id: first.metadata.id))
        } else if replacement == "upload" || replacement == "pending" || replacement == "quarantined" {
            upload = try await renewed.stage(data: bytes, filename: "replacement.txt", declaredMIMEType: "text/plain")
            if let upload {
                if replacement == "quarantined" { try await renewed.abort(upload) }
                else if replacement == "pending" {
                    let interrupted = AttachmentLifecycle(store: store, references: references, clock: { renewedAt },
                        faultInjector: { point in if point == .afterAbortDatabase { throw InjectedAttachmentFailure.crash } })
                    await #expect(throws: InjectedAttachmentFailure.self) { try await interrupted.abort(upload) }
                }
            }
        } else if replacement == "retired" { try await references.deleteBlobRecord(id: first.metadata.id) }
        hold.release()
        #expect(try await collecting.value.deleted == (replacement == "none" ? 1 : 0))
        #expect(try await store.containsQuarantined(id: first.metadata.id) == (replacement != "none"))
        let blob = try await references.blob(id: first.metadata.id)
        let expectedState: AttachmentIndexState? = replacement == "none" || replacement == "retired" ? nil
            : replacement == "reference" ? .active : replacement == "pending" ? .quarantinePending : .quarantined
        #expect(blob?.state == expectedState)
        #expect(blob?.quarantineAt == (replacement == "upload" ? now
            : replacement == "pending" || replacement == "quarantined" ? renewedAt : nil))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == (replacement == "upload" ? upload.map { [$0.id] } ?? [] : []))
        if let adopting {
            referenceHold.release()
            do { try await adopting.value } catch { Issue.record(error) }
        }
        if let upload, replacement == "upload" { _ = try await renewed.commit(upload, to: owner) }
        if replacement == "reference" || replacement == "upload" {
            let restoredBytes = try? await renewed.data(for: first.metadata, owner: owner)
            #expect(restoredBytes == bytes)
            try await renewed.removeReference(blobID: first.metadata.id, owner: owner)
        } else if replacement == "pending" { try await renewed.finishPendingRemovals() }
        else if replacement == "retired" {
            #expect(try await renewed.reconcile().quarantinedUnindexedBlobs == 1)
        }
        if replacement != "none" {
            #expect(try await references.blob(id: first.metadata.id)?.quarantineAt == renewedAt)
            let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { renewedAt.addingTimeInterval(59) })
            #expect(try await early.collectGarbage().deleted == 0)
            #expect(try await store.containsQuarantined(id: first.metadata.id))
            let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { renewedAt.addingTimeInterval(61) })
            #expect(try await later.collectGarbage().deleted == 1)
        }
        #expect(try await references.blob(id: first.metadata.id) == nil)
        #expect(try await !store.containsActive(id: first.metadata.id))
        #expect(try await !store.containsQuarantined(id: first.metadata.id))
    }

    @Test(arguments: ["none", "upload", "reference", "pending", "quarantined", "collected"])
    func oldGarbageCollectionRetiresOnlyItsQuarantineSnapshot(replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = GarbageCollectionDeleteHold()
        defer { hold.release() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("New bytes must keep their own quarantine authority".utf8)
        let first = try await initial.stage(data: bytes, filename: "old-gc.txt", declaredMIMEType: "text/plain")
        try await initial.abort(first)
        let collector = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) }, faultInjector: { hold.inject($0) })
        let collecting = Task { try await collector.collectGarbage() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        #expect(try await !store.containsActive(id: first.metadata.id))
        #expect(try await !store.containsQuarantined(id: first.metadata.id))
        let renewedAt = now.addingTimeInterval(62)
        let renewed = AttachmentLifecycle(store: store, references: references, clock: { renewedAt })
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let hasReplacement = replacement != "none" && replacement != "collected"
        var upload: StagedAttachment?
        var staging: Task<StagedAttachment, Error>?
        if hasReplacement {
            // Ingest can prepare active bytes, but admission waits until the
            // collector's SQLite writer transaction has finished retirement.
            staging = Task { try await renewed.stage(data: bytes, filename: "new-gc.txt", declaredMIMEType: "text/plain") }
            while ContinuousClock.now < deadline {
                if try await store.containsActive(id: first.metadata.id) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(try await store.data(for: first.metadata) == bytes)
        }
        hold.release()
        #expect(try await collecting.value.deleted == 1)
        if let staging {
            upload = try await staging.value
            if let upload {
                if replacement == "reference" { _ = try await renewed.commit(upload, to: owner) }
                else if replacement == "quarantined" { try await renewed.abort(upload) }
                else if replacement == "pending" {
                    let interrupted = AttachmentLifecycle(store: store, references: references, clock: { renewedAt },
                        faultInjector: { point in if point == .afterAbortDatabase { throw InjectedAttachmentFailure.crash } })
                    await #expect(throws: InjectedAttachmentFailure.self) { try await interrupted.abort(upload) }
                }
            }
        } else if replacement == "collected" {
            let peer = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { renewedAt })
            #expect(try await peer.collectGarbage().deleted == 0)
        }
        #expect(try await references.referenceCount(blobID: first.metadata.id) == (replacement == "reference" ? 1 : 0))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == (replacement == "upload" ? upload.map { [$0.id] } ?? [] : []))
        let blob = try await references.blob(id: first.metadata.id)
        let expectedState: AttachmentIndexState? = !hasReplacement || replacement == "upload" ? nil : replacement == "reference" ? .active
            : replacement == "pending" ? .quarantinePending : .quarantined
        #expect(blob?.state == expectedState)
        #expect(blob?.quarantineAt == (!hasReplacement || replacement == "reference" || replacement == "upload" ? nil : renewedAt))
        #expect(try await store.containsActive(id: first.metadata.id) == (hasReplacement && replacement != "quarantined"))
        #expect(try await store.containsQuarantined(id: first.metadata.id) == (replacement == "quarantined"))
        let usage = try await renewed.usage()
        #expect(usage.activeBytes + usage.quarantinedBytes + usage.stagedBytes == (hasReplacement ? Int64(bytes.count) : 0))
        #expect(usage.uniqueBlobCount == (hasReplacement ? 1 : 0))
        if let upload, replacement == "upload" { _ = try await renewed.commit(upload, to: owner) }
        if replacement == "upload" || replacement == "reference" {
            #expect(try await renewed.data(for: first.metadata, owner: owner) == bytes)
            try await renewed.removeReference(blobID: first.metadata.id, owner: owner)
        } else if replacement == "pending" { try await renewed.finishPendingRemovals() }
        if hasReplacement {
            #expect(try await references.blob(id: first.metadata.id)?.quarantineAt == renewedAt)
            let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { renewedAt.addingTimeInterval(59) })
            #expect(try await early.collectGarbage().deleted == 0)
            let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { renewedAt.addingTimeInterval(61) })
            #expect(try await later.collectGarbage().deleted == 1)
        }
        #expect(try await references.blob(id: first.metadata.id) == nil)
        #expect(try await !store.containsActive(id: first.metadata.id))
        #expect(try await !store.containsQuarantined(id: first.metadata.id))
    }

    @Test(arguments: ["unchanged", "pending", "completed"])
    func oldReconciliationCannotBackdateANewerRemoval(transition: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let clock = AttachmentReplayClock(now.addingTimeInterval(10))
        let oldHold = QuarantineRestoreHold(), newHold = QuarantineRestoreHold()
        defer {
            oldHold.releaseQuarantine(); oldHold.releaseRestore()
            newHold.releaseQuarantine(); newHold.releaseRestore()
        }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("An old inventory cannot shorten a new removal grace period".utf8)
        let upload = try await initial.stage(data: bytes, filename: "pending-deadline.txt", declaredMIMEType: "text/plain")
        try await initial.abort(upload)
        // Recovery fixture: an interrupted restore left active bytes with
        // the completed quarantine index from the earlier transition.
        try await store.restore(id: upload.metadata.id)
        let maintenance = AttachmentLifecycle(store: store, references: references, clock: { clock.now() },
            faultInjector: { oldHold.inject($0) })
        let reconciling = Task { try await maintenance.reconcile() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !oldHold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(oldHold.hasQuarantined)
        let renewedAt = now.addingTimeInterval(30)
        var retiring: Task<Void, Error>?
        if transition != "unchanged" {
            let renewed = AttachmentLifecycle(store: store, references: references, clock: { renewedAt })
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            try await renewed.addReference(upload.metadata, owner: owner)
            #expect(try await renewed.data(for: upload.metadata, owner: owner) == bytes)
            if transition == "pending" {
                let delayedRemoval = AttachmentLifecycle(store: store, references: references, clock: { renewedAt },
                    faultInjector: { newHold.inject($0) })
                retiring = Task { try await delayedRemoval.removeReference(blobID: upload.metadata.id, owner: owner) }
                while !newHold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                try #require(newHold.hasQuarantined)
                #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantinePending)
            } else { try await renewed.removeReference(blobID: upload.metadata.id, owner: owner) }
            #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == renewedAt)
        }
        clock.advance(30)
        oldHold.releaseQuarantine(); _ = try await reconciling.value
        let expectedAt = transition == "unchanged" ? now : renewedAt
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == expectedAt)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.uploads().isEmpty)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
        let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await early.collectGarbage().deleted == (transition == "unchanged" ? 1 : 0))
        if transition != "unchanged" {
            #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == renewedAt)
            #expect(try await store.containsQuarantined(id: upload.metadata.id))
        }
        newHold.releaseQuarantine()
        if let retiring { try await retiring.value }
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(91) })
        #expect(try await later.collectGarbage().deleted == (transition == "unchanged" ? 0 : 1))
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test(arguments: ["abort", "remove"])
    func unfinishedQuarantineStillUsesItsFileCompletionTime(entry: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), clock = AttachmentReplayClock(now)
        let hold = QuarantineRestoreHold()
        defer { hold.releaseQuarantine(); hold.releaseRestore() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let upload = try await initial.stage(data: Data("An unfinished quarantine can complete later".utf8),
            filename: "completion-time.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        if entry == "remove" { _ = try await initial.commit(upload, to: owner) }
        let delayed = AttachmentLifecycle(store: store, references: references, clock: { clock.now() },
            faultInjector: { hold.inject($0) })
        let cleaning = Task {
            if entry == "abort" { try await delayed.abort(upload) }
            else { try await delayed.removeReference(blobID: upload.metadata.id, owner: owner) }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasQuarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantinePending)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        clock.advance(30)
        hold.releaseQuarantine(); try await cleaning.value
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now.addingTimeInterval(30))
        let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await early.collectGarbage().deleted == 0)
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(91) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test(arguments: ["single", "message", "conversation"])
    func repeatedReferenceRemovalKeepsCompletedQuarantineDeadline(entry: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("Completed quarantine must survive removal replay".utf8)
        let upload = try await initial.stage(data: bytes, filename: "replay.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await initial.commit(upload, to: owner)
        try await initial.removeReference(blobID: upload.metadata.id, owner: owner)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        let retry = AttachmentLifecycle(store: store, references: references, clock: { now.addingTimeInterval(30) })
        if entry == "single" { try await retry.removeReference(blobID: upload.metadata.id, owner: owner) }
        else if entry == "message" { try await retry.removeReferences(owner: owner) }
        else { try await retry.removeReferences(conversationID: owner.conversationID) }
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.uploads().isEmpty)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test(arguments: ["abort", "remove"])
    func lateQuarantineCompletionKeepsTheAlreadyCompletedDeadline(entry: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), clock = AttachmentReplayClock(now)
        let hold = QuarantineRestoreHold()
        defer { hold.releaseQuarantine(); hold.releaseRestore() }
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let upload = try await initial.stage(data: Data("The first completed quarantine owns its deadline".utf8),
            filename: "late.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        if entry == "remove" { _ = try await initial.commit(upload, to: owner) }
        let delayed = AttachmentLifecycle(store: store, references: references, clock: { clock.now() },
            faultInjector: { hold.inject($0) })
        let cleaning = Task {
            if entry == "abort" { try await delayed.abort(upload) }
            else { try await delayed.removeReference(blobID: upload.metadata.id, owner: owner) }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasQuarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantinePending)
        try await initial.finishPendingRemovals()
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        clock.advance(30)
        hold.releaseQuarantine(); try await cleaning.value
        #expect(!hold.hasRestored)
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.uploads().isEmpty)
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test(arguments: ["reference", "upload"])
    func aNewOwnerStartsANewQuarantineGracePeriod(kind: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let bytes = Data("A new owner gets a fresh quarantine deadline".utf8)
        let upload = try await initial.stage(data: bytes, filename: "fresh.txt", declaredMIMEType: "text/plain")
        try await initial.abort(upload)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        let renewedAt = now.addingTimeInterval(30)
        let renewed = AttachmentLifecycle(store: store, references: references, clock: { renewedAt })
        if kind == "reference" {
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            try await renewed.addReference(upload.metadata, owner: owner)
            #expect(try await renewed.data(for: upload.metadata, owner: owner) == bytes)
            try await renewed.removeReference(blobID: upload.metadata.id, owner: owner)
        } else {
            let replacement = try await renewed.stage(data: bytes, filename: "new-upload.txt", declaredMIMEType: "text/plain")
            #expect(try await references.upload(token: replacement.id)?.token == replacement.id)
            try await renewed.abort(replacement)
        }
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == renewedAt)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.uploads().isEmpty)
        let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await early.collectGarbage().deleted == 0)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == renewedAt)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(91) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
    }

    @Test func repeatedReferenceRemovalStillFinishesPendingFileWork() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, initial) = try fixture(at: sandbox, now: now)
        let upload = try await initial.stage(data: Data("Retry an unfinished file move".utf8),
            filename: "pending.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await initial.commit(upload, to: owner)
        let interrupted = AttachmentLifecycle(store: store, references: references, clock: { now },
            faultInjector: { point in if point == .afterRemoveReferenceDatabase { throw InjectedAttachmentFailure.crash } })
        await #expect(throws: InjectedAttachmentFailure.self) {
            try await interrupted.removeReference(blobID: upload.metadata.id, owner: owner)
        }
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantinePending)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await store.containsActive(id: upload.metadata.id))
        let completedAt = now.addingTimeInterval(30)
        let retry = AttachmentLifecycle(store: store, references: references, clock: { completedAt })
        try await retry.removeReference(blobID: upload.metadata.id, owner: owner)
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == completedAt)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
        let early = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await early.collectGarbage().deleted == 0)
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(91) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
    }

    @Test(arguments: ["commit", "addReference"], [false, true])
    func referenceRestoreCannotOverrideLaterRemoval(entry: String, retire: Bool) async throws {
        try await verifyReferenceRestore(entry: entry, change: retire ? "remove" : "keep")
    }

    @Test(arguments: ["commit", "addReference"], ["upload", "deleted"])
    func referenceRestorePreservesReplacementUploadsAndRetiredIndex(entry: String, replacement: String) async throws {
        try await verifyReferenceRestore(entry: entry, change: replacement)
    }

    private func verifyReferenceRestore(entry: String, change: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = ReferenceCommitHold()
        defer { hold.release() }
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let bytes = Data("A late reference restore must respect removal".utf8)
        let upload = try await normal.stage(data: bytes, filename: "reference.txt", declaredMIMEType: "text/plain")
        let metadata = upload.metadata
        if entry == "addReference" {
            let priorOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            _ = try await normal.commit(upload, to: priorOwner)
            try await normal.removeReference(blobID: metadata.id, owner: priorOwner)
        }
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let delayed = AttachmentLifecycle(store: store, references: references, clock: { now },
            faultInjector: { hold.inject($0) })
        let restoring = Task {
            if entry == "commit" { _ = try await delayed.commit(upload, to: owner) }
            else { try await delayed.addReference(metadata, owner: owner) }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        #expect(try await references.isReferenced(blobID: metadata.id, owner: owner))
        #expect(try await references.upload(token: upload.id) == nil)
        var replacement: StagedAttachment?
        if change != "keep" { try await normal.removeReference(blobID: metadata.id, owner: owner) }
        if change == "upload" {
            replacement = try await normal.stage(data: bytes, filename: "replacement.txt", declaredMIMEType: "text/plain")
        } else if change == "deleted" { try await references.deleteBlobRecord(id: metadata.id) }
        hold.release(); try await restoring.value
        let reachable = change == "keep" || change == "upload"
        #expect(try await references.referenceCount(blobID: metadata.id) == (change == "keep" ? 1 : 0))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == replacement.map { [$0.id] } ?? [])
        #expect(try await references.blob(id: metadata.id)?.state == (change == "deleted" ? nil : reachable ? .active : .quarantined))
        #expect(try await store.containsActive(id: metadata.id) == reachable)
        #expect(try await store.containsQuarantined(id: metadata.id) == !reachable)
        if change == "keep" { #expect(try await normal.data(for: metadata, owner: owner) == bytes) }
        else if change == "upload" { #expect(try await store.data(for: metadata) == bytes) }
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == (change == "remove" ? 1 : 0))
        #expect((try await references.blob(id: metadata.id) != nil) == reachable)
        #expect(try await store.containsActive(id: metadata.id) == reachable)
        #expect(try await store.containsQuarantined(id: metadata.id) == (change == "deleted"))
        if let replacement {
            #expect(try await references.upload(token: replacement.id)?.token == replacement.id)
            let newOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            _ = try await normal.commit(replacement, to: newOwner)
            #expect(try await normal.data(for: metadata, owner: newOwner) == bytes)
        } else if change == "deleted" {
            #expect(try await later.reconcile().quarantinedUnindexedBlobs == 1)
            let final = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { now.addingTimeInterval(122) })
            #expect(try await final.collectGarbage().deleted == 1)
            #expect(try await references.blob(id: metadata.id) == nil)
            #expect(try await !store.containsActive(id: metadata.id))
            #expect(try await !store.containsQuarantined(id: metadata.id))
        }
    }

    @Test(arguments: [false, true])
    func reconciliationPreservesLiveStagedUploads(indexed: Bool) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let bytes = Data("A staged owner must survive maintenance".utf8)
        var upload = try await normal.stage(data: bytes, filename: "staged.txt", declaredMIMEType: "text/plain")
        if indexed {
            try await normal.abort(upload)
            upload = try await normal.stage(data: bytes, filename: "replacement.txt", declaredMIMEType: "text/plain")
        }
        let configuration = AttachmentLifecycleConfiguration(quarantineGracePeriod: 60, stagedUploadLifetime: 600)
        let maintenance = AttachmentLifecycle(store: store, references: references, configuration: configuration, clock: { now })
        let report = try await maintenance.reconcile()
        #expect(report.quarantinedUnindexedBlobs == 0)
        #expect(try await references.uploads().map(\.token) == [upload.id])
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        #expect(try await references.blob(id: upload.metadata.id)?.state == (indexed ? .active : nil))
        #expect(try await store.containsActive(id: upload.metadata.id))
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
        let stagedBytes = try? await store.data(for: upload.metadata)
        #expect(stagedBytes == bytes)
        let usage = try await maintenance.usage()
        #expect(usage.activeBytes == (indexed ? Int64(bytes.count) : 0))
        #expect(usage.stagedBytes == (indexed ? 0 : Int64(bytes.count)))
        #expect(usage.quarantinedBytes == 0)
        let later = AttachmentLifecycle(store: store, references: references, configuration: configuration,
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == 0)
        #expect(try await references.upload(token: upload.id)?.token == upload.id)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let committed = try? await normal.commit(upload, to: owner)
        #expect(committed?.id == upload.metadata.id)
        let committedBytes = try? await normal.data(for: upload.metadata, owner: owner)
        #expect(committedBytes == bytes)
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 1)
        #expect(try await references.upload(token: upload.id) == nil)
    }

    @Test(arguments: ["upload", "reference", "none"])
    func unindexedAdoptionKeepsLaterOwnersReachable(replacement: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = UnindexedAdoptionHold()
        defer { hold.release() }
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let bytes = Data("New owners can arrive after orphan adoption".utf8)
        // Recovery fixture: bytes survived a crash before upload registration.
        let metadata = try await store.ingest(data: bytes, filename: "orphan.txt", declaredMIMEType: "text/plain")
        let configuration = AttachmentLifecycleConfiguration(quarantineGracePeriod: 60, stagedUploadLifetime: 600)
        let maintenance = AttachmentLifecycle(store: store, references: references, configuration: configuration,
            clock: { now }, faultInjector: { hold.inject($0) })
        let recovering = Task { try await maintenance.reconcile() }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(hold.hasEntered)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        var upload: StagedAttachment?
        if replacement != "none" {
            upload = try await normal.stage(data: bytes, filename: "new-owner.txt", declaredMIMEType: "text/plain")
            if let upload, replacement == "reference" { _ = try await normal.commit(upload, to: owner) }
        }
        hold.release()
        #expect(try await recovering.value.quarantinedUnindexedBlobs == 1)
        let reachable = replacement != "none"
        #expect(try await references.referenceCount(blobID: metadata.id) == (replacement == "reference" ? 1 : 0))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == (replacement == "upload" ? upload.map { [$0.id] } ?? [] : []))
        #expect(try await references.blob(id: metadata.id)?.state == (reachable ? .active : .quarantined))
        #expect(try await store.containsActive(id: metadata.id) == reachable)
        #expect(try await store.containsQuarantined(id: metadata.id) == !reachable)
        let stagedBytes = try? await store.data(for: metadata)
        #expect(stagedBytes == (reachable ? bytes : nil))
        let later = AttachmentLifecycle(store: store, references: references, configuration: configuration,
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == (reachable ? 0 : 1))
        #expect((try await references.blob(id: metadata.id) != nil) == reachable)
        if let upload, replacement == "upload" {
            #expect(try await references.upload(token: upload.id)?.token == upload.id)
            let committed = try? await normal.commit(upload, to: owner)
            #expect(committed?.id == metadata.id)
        }
        if reachable {
            let committedBytes = try? await normal.data(for: metadata, owner: owner)
            #expect(committedBytes == bytes)
            #expect(try await !store.containsQuarantined(id: metadata.id))
        }
    }

    @Test(arguments: ["orphan", "upload", "reference", "pending", "quarantined"])
    func orphanRegistrationPreservesNewerOwnershipAndIndex(kind: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let bytes = Data("Keep the newer authoritative index".utf8)
        let metadata = try await store.ingest(data: bytes, filename: "index.txt", declaredMIMEType: "text/plain")
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        var upload: StagedAttachment?
        if kind != "orphan" {
            upload = try await normal.stage(data: bytes, filename: "owner.txt", declaredMIMEType: "text/plain")
            if let upload, kind != "upload" {
                _ = try await normal.commit(upload, to: owner)
                if kind == "pending" { _ = try await references.removeReference(blobID: metadata.id, owner: owner, now: now) }
                else if kind == "quarantined" { try await normal.removeReference(blobID: metadata.id, owner: owner) }
            }
        }
        let before = try await references.blob(id: metadata.id)
        let adopted = try await references.recordUnindexedBlob(id: metadata.id,
            byteCount: kind == "orphan" ? metadata.byteCount : metadata.byteCount + 100,
            at: now.addingTimeInterval(30))
        #expect(adopted == (kind == "orphan"))
        let after = try await references.blob(id: metadata.id)
        if kind == "orphan" {
            #expect(after?.id == metadata.id)
            #expect(after?.byteCount == metadata.byteCount)
            #expect(after?.state == .quarantined)
            #expect(after?.quarantineAt == now.addingTimeInterval(30))
        } else { #expect(after == before) }
        let replayed = try await references.recordUnindexedBlob(id: metadata.id,
            byteCount: metadata.byteCount + 200, at: now.addingTimeInterval(40))
        #expect(!replayed)
        #expect(try await references.blob(id: metadata.id) == after)
        #expect(try await references.referenceCount(blobID: metadata.id) == (kind == "reference" ? 1 : 0))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == (kind == "upload" ? upload.map { [$0.id] } ?? [] : []))
        if kind == "reference" { #expect(try await normal.data(for: metadata, owner: owner) == bytes) }
    }

    @Test func reconciliationPreservesExistingQuarantineDeadline() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let upload = try await normal.stage(data: Data("Keep the original grace deadline".utf8),
            filename: "deadline.txt", declaredMIMEType: "text/plain")
        try await normal.abort(upload)
        // Interrupted transition: bytes are active again but the older
        // quarantine index and its original deadline remain authoritative.
        try await store.restore(id: upload.metadata.id)
        let configuration = AttachmentLifecycleConfiguration(quarantineGracePeriod: 60, stagedUploadLifetime: 600)
        let maintenance = AttachmentLifecycle(store: store, references: references, configuration: configuration,
            clock: { now.addingTimeInterval(30) })
        #expect(try await maintenance.reconcile().repairedTransitions == 1)
        #expect(try await references.blob(id: upload.metadata.id)?.quarantineAt == now)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
        let later = AttachmentLifecycle(store: store, references: references, configuration: configuration,
            clock: { now.addingTimeInterval(61) })
        #expect(try await later.collectGarbage().deleted == 1)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await !store.containsQuarantined(id: upload.metadata.id))
    }

    @Test(arguments: ["reconcile", "garbage"], [false, true])
    func maintenanceRestoreCannotOverrideLaterReferenceRemoval(entry: String, retire: Bool) async throws {
        try await verifyMaintenanceRestore(entry: entry, change: retire ? "remove" : "keep")
    }

    @Test(arguments: ["reconcile", "garbage"], ["upload", "deleted"])
    func maintenanceRestorePreservesReplacementUploadsAndRetiredIndex(entry: String, replacement: String) async throws {
        try await verifyMaintenanceRestore(entry: entry, change: replacement)
    }

    private func verifyMaintenanceRestore(entry: String, change: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = QuarantineRestoreHold()
        defer { hold.releaseQuarantine(); hold.releaseRestore() }
        hold.releaseQuarantine()
        let (store, references, normal) = try fixture(at: sandbox, now: now)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let bytes = Data("Maintenance must respect the current reference".utf8)
        let upload = try await normal.stage(data: bytes, filename: "maintenance.txt", declaredMIMEType: "text/plain")
        let metadata = try await normal.commit(upload, to: owner)
        // Controlled recovery fixture: canonical ownership is retained while
        // the file/index still describe an older quarantine transition.
        try await store.quarantine(id: metadata.id)
        try await references.markQuarantined(id: metadata.id, at: now)
        let maintenance = AttachmentLifecycle(store: store, references: references, clock: { now },
            faultInjector: { hold.inject($0) })
        let recovering = Task {
            if entry == "reconcile" { _ = try await maintenance.reconcile() }
            else { _ = try await maintenance.collectGarbage() }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasRestored, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasRestored)
        #expect(try await store.containsActive(id: metadata.id))
        var replacement: StagedAttachment?
        if change != "keep" { try await normal.removeReference(blobID: metadata.id, owner: owner) }
        if change == "upload" {
            replacement = try await normal.stage(data: bytes, filename: "replacement.txt", declaredMIMEType: "text/plain")
        } else if change == "deleted" { try await references.deleteBlobRecord(id: metadata.id) }
        hold.releaseRestore(); try await recovering.value
        let reachable = change == "keep" || change == "upload"
        #expect(try await references.referenceCount(blobID: metadata.id) == (change == "keep" ? 1 : 0))
        let uploads = try await references.uploads()
        #expect(uploads.map(\.token) == replacement.map { [$0.id] } ?? [])
        let state = try await references.blob(id: metadata.id)?.state
        #expect(state == (change == "deleted" ? nil : reachable ? .active : .quarantined))
        #expect(try await store.containsActive(id: metadata.id) == reachable)
        // Staging identical content can leave the older quarantine copy;
        // committing that upload performs the normal duplicate-file restore.
        #expect(try await store.containsQuarantined(id: metadata.id) == (!reachable || replacement != nil))
        if change == "keep" { #expect(try await normal.data(for: metadata, owner: owner) == bytes) }
        else if reachable { #expect(try await store.data(for: metadata) == bytes) }
        let later = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
            clock: { now.addingTimeInterval(61) })
        let collected = try await later.collectGarbage()
        #expect(collected.deleted == (change == "remove" ? 1 : 0))
        #expect((try await references.blob(id: metadata.id) != nil) == reachable)
        #expect(try await store.containsActive(id: metadata.id) == reachable)
        #expect(try await store.containsQuarantined(id: metadata.id) == (change == "deleted" || replacement != nil))
        if let replacement {
            #expect(try await references.upload(token: replacement.id)?.token == replacement.id)
            let newOwner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            _ = try await normal.commit(replacement, to: newOwner)
            #expect(try await normal.data(for: metadata, owner: newOwner) == bytes)
            #expect(try await !store.containsQuarantined(id: metadata.id))
        } else if change == "deleted" {
            let adopted = try await later.reconcile()
            #expect(adopted.quarantinedUnindexedBlobs == 1)
            let final = AttachmentLifecycle(store: store, references: references, configuration: .init(quarantineGracePeriod: 60),
                clock: { now.addingTimeInterval(122) })
            #expect(try await final.collectGarbage().deleted == 1)
            #expect(try await references.blob(id: metadata.id) == nil)
            #expect(try await !store.containsActive(id: metadata.id))
            #expect(try await !store.containsQuarantined(id: metadata.id))
        }
    }

    @Test(arguments: ["upload", "reference", "retired"])
    func lateQuarantineRestoreCannotReviveARetiredReplacementUpload(replacementState: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = QuarantineRestoreHold()
        defer { hold.releaseQuarantine(); hold.releaseRestore() }
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments"))
        let references = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "index.sqlite"))
        let lifecycle = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: { hold.inject($0) })
        let bytes = Data("Replacement upload ownership".utf8)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let retireReplacement = replacementState == "retired"
        let first = try await lifecycle.stage(data: bytes, filename: "first.txt", declaredMIMEType: "text/plain")
        let cleanup = Task { try await lifecycle.abort(first) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasQuarantined)
        let replacement = StagedAttachment(id: UUID(), metadata: first.metadata)
        try await references.registerUpload(replacement, stagedAt: now)
        hold.releaseQuarantine()
        while !hold.hasRestored, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasRestored)
        if retireReplacement { _ = try await references.abortUpload(token: replacement.id, now: now) }
        else if replacementState == "reference" { _ = try await references.commitUpload(token: replacement.id, owner: owner, now: now) }
        hold.releaseRestore(); try await cleanup.value
        #expect(try await references.referenceCount(blobID: first.metadata.id) == (replacementState == "reference" ? 1 : 0))
        #expect(try await references.uploads().count == (replacementState == "upload" ? 1 : 0))
        #expect(try await references.blob(id: first.metadata.id)?.state == (retireReplacement ? .quarantined : .active))
        #expect(try await store.containsActive(id: first.metadata.id) == !retireReplacement)
        #expect(try await store.containsQuarantined(id: first.metadata.id) == retireReplacement)
        if !retireReplacement {
            if replacementState == "upload" { _ = try await lifecycle.commit(replacement, to: owner) }
            #expect(try await lifecycle.data(for: first.metadata, owner: owner) == bytes)
        }
    }

    @Test func quarantineCompletionDoesNotRestoreADeletedIndexRow() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), hold = QuarantineRestoreHold()
        defer { hold.releaseQuarantine(); hold.releaseRestore() }
        let store = AttachmentStore(rootURL: sandbox.appending(path: "attachments"))
        let references = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "index.sqlite"))
        let lifecycle = AttachmentLifecycle(store: store, references: references, clock: { now }, faultInjector: { hold.inject($0) })
        let upload = try await lifecycle.stage(data: Data("Retired index bytes".utf8), filename: "retired.txt", declaredMIMEType: "text/plain")
        let cleanup = Task { try await lifecycle.abort(upload) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasQuarantined, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasQuarantined)
        try await references.deleteBlobRecord(id: upload.metadata.id)
        hold.releaseQuarantine(); try await cleanup.value
        #expect(!hold.hasRestored)
        #expect(try await references.blob(id: upload.metadata.id) == nil)
        #expect(try await references.uploads().isEmpty)
        #expect(try await store.containsQuarantined(id: upload.metadata.id))
        #expect(try await !store.containsActive(id: upload.metadata.id))
        let report = try await lifecycle.reconcile()
        #expect(report.quarantinedUnindexedBlobs == 1)
        #expect(try await references.blob(id: upload.metadata.id)?.state == .quarantined)
    }

    @Test(arguments: ["none", "reference", "upload"])
    func quarantineCompletionCannotOverwriteAReferenceOrUpload(kind: String) async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let now = Date(timeIntervalSince1970: 10_000)
        let (store, repository, lifecycle) = try fixture(at: sandbox, now: now)
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let bytes = Data("retain reachable quarantine bytes".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "reachable.txt", declaredMIMEType: "text/plain")
        let metadata = try await lifecycle.commit(upload, to: owner)
        _ = try await repository.removeReference(blobID: metadata.id, owner: owner, now: now)
        if kind == "reference" {
            try await repository.addReference(metadata: metadata, owner: .init(conversationID: UUID(), messageID: UUID()), now: now)
        } else if kind == "upload" {
            _ = try await lifecycle.stage(data: bytes, filename: "new-upload.txt", declaredMIMEType: "text/plain")
        }
        let marked = try await repository.markQuarantinedIfUnreachable(id: metadata.id, at: now)
        #expect(marked == (kind == "none"))
        if kind != "none" {
            #expect(try await store.data(for: metadata) == bytes)
            #expect(try await repository.blob(id: metadata.id)?.state != .quarantined)
        }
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
