import CryptoKit
import Darwin
import Foundation
import Testing
import FiliconDomain
import FiliconAppServices
import FiliconPersistence

private final class AttachmentFileProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private let holdDuplicate: Bool
    private var attempted = false, duplicate = false, finished = false, released = false
    init(holdDuplicate: Bool = false) { self.holdDuplicate = holdDuplicate }
    var hasAttempted: Bool { lock.withLock { attempted } }
    var hasValidatedDuplicate: Bool { lock.withLock { duplicate } }
    var hasFinished: Bool { lock.withLock { finished } }
    func finish() { lock.withLock { finished = true } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentStoreFaultPoint) {
        if point == .beforeFileCoordination { lock.withLock { attempted = true }; return }
        let shouldWait = lock.withLock {
            let first = !duplicate; duplicate = true
            return holdDuplicate && first
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

@Suite("Attachment store")
struct AttachmentTests {
    @Test(arguments: ["quarantine", "restore"])
    func oppositeTransfersWaitForTheSameRoot(firstOperation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let second = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let moving = Task {
            if firstOperation == "quarantine" { try await first.quarantine(id: f.metadata.id) }
            else { try await first.restore(id: f.metadata.id) }
        }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let reversing = Task {
            defer { peer.finish() }
            if firstOperation == "quarantine" { try await second.restore(id: f.metadata.id) }
            else { try await second.quarantine(id: f.metadata.id) }
        }
        try await expectFileOperationWaits(peer)
        held.release()
        try await moving.value; try await reversing.value
        let expected = firstOperation == "quarantine" ? f.active : f.quarantine
        let other = firstOperation == "quarantine" ? f.quarantine : f.active
        #expect((try? Data(contentsOf: expected)) == f.bytes)
        #expect(!FileManager.default.fileExists(atPath: other.path))
        let inventory = try await second.inventory()
        #expect(inventory.active.count + inventory.quarantined.count == 1)
        if (try? Data(contentsOf: expected)) == f.bytes {
            try await second.restore(id: f.metadata.id)
            #expect(try await second.data(for: f.metadata) == f.bytes)
        }
    }

    @Test(arguments: ["garbage", "delete-quarantine", "remove-active"])
    func deletionWaitsForATransferRootLock(operation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let second = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let now = Date(timeIntervalSince1970: 10_000)
        let references = try AttachmentReferenceRepository(databaseURL: f.sandbox.appending(path: "index.sqlite"))
        #expect(try await references.recordUnindexedBlob(id: f.metadata.id, byteCount: f.metadata.byteCount, at: now))
        let collector = AttachmentLifecycle(store: second, references: references,
            configuration: .init(quarantineGracePeriod: 60), clock: { now.addingTimeInterval(61) })
        let moving = Task { try await first.restore(id: f.metadata.id) }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let deleting = Task<AttachmentGarbageCollectionReport?, Error> {
            defer { peer.finish() }
            if operation == "garbage" { return try await collector.collectGarbage() }
            if operation == "delete-quarantine" { try await second.deleteQuarantined(id: f.metadata.id) }
            else { try await second.remove(id: f.metadata.id) }
            return nil
        }
        try await expectFileOperationWaits(peer)
        held.release()
        try await moving.value
        let report = try await deleting.value
        if operation == "garbage" {
            #expect(report?.deleted == 1)
            #expect(try await references.blob(id: f.metadata.id) == nil)
        }
        #expect(!FileManager.default.fileExists(atPath: f.quarantine.path))
        if operation == "remove-active" { #expect(!FileManager.default.fileExists(atPath: f.active.path)) }
        else { #expect((try? Data(contentsOf: f.active)) == f.bytes) }
    }

    @Test(arguments: ["stage", "commit", "reference"])
    func ownershipAdmissionWaitsForAFileTransfer(entry: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let database = f.sandbox.appending(path: "index.sqlite")
        let references = try AttachmentReferenceRepository(databaseURL: database)
        let observer = try AttachmentReferenceRepository(databaseURL: database)
        let initial = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references, clock: { now })
        let original: StagedAttachment?
        if entry == "commit" {
            original = try await initial.stage(data: f.bytes, filename: f.metadata.filename, declaredMIMEType: f.metadata.mimeType)
        } else { original = nil }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let incoming = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) }),
            references: references, clock: { now })
        let moving = Task { try await first.quarantine(id: f.metadata.id) }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let admitting = Task<StagedAttachment?, Error> {
            defer { peer.finish() }
            if entry == "stage" {
                return try await incoming.stage(data: f.bytes, filename: f.metadata.filename, declaredMIMEType: f.metadata.mimeType)
            }
            if let original { _ = try await incoming.commit(original, to: owner) }
            else { try await incoming.addReference(f.metadata, owner: owner) }
            return nil
        }
        try await expectFileOperationWaits(peer)
        #expect(try await observer.referenceCount(blobID: f.metadata.id) == 0)
        #expect(try await observer.blob(id: f.metadata.id) == nil)
        #expect(try await observer.uploads().map(\.token) == original.map { [$0.id] } ?? [])
        held.release()
        try await moving.value
        if let staged = try await admitting.value { _ = try await incoming.commit(staged, to: owner) }
        #expect((try? await incoming.data(for: f.metadata, owner: owner)) == f.bytes)
        #expect(try await observer.referenceCount(blobID: f.metadata.id) == 1)
        #expect(try await observer.uploads().isEmpty)
    }

    @Test(arguments: ["quarantine", "restore"])
    func transferWaitsForAnIndependentProcessRootLock(operation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let ready = f.sandbox.appending(path: "lock-ready"), release = f.sandbox.appending(path: "release-lock")
        let process = Process()
        let terminated = AttachmentFileProbe()
        process.terminationHandler = { _ in terminated.finish() }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, os, sys, time
        root, ready, release = sys.argv[1:]
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        fcntl.flock(fd, fcntl.LOCK_EX)
        open(ready, 'x').close()
        deadline = time.monotonic() + 10
        while not os.path.exists(release):
            if time.monotonic() > deadline: sys.exit(2)
            time.sleep(0.01)
        os.close(fd)
        """, f.root.path, ready.path, release.path]
        process.standardOutput = Pipe(); process.standardError = Pipe()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await waitForFileProbe { FileManager.default.fileExists(atPath: ready.path) }
        let peer = AttachmentFileProbe()
        let store = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let moving = Task {
            defer { peer.finish() }
            if operation == "quarantine" { try await store.quarantine(id: f.metadata.id) }
            else { try await store.restore(id: f.metadata.id) }
        }
        try await expectFileOperationWaits(peer)
        #expect((try? Data(contentsOf: f.active)) == f.bytes)
        #expect((try? Data(contentsOf: f.quarantine)) == f.bytes)
        try Data().write(to: release)
        try await waitForFileProbe { terminated.hasFinished }
        #expect(process.terminationStatus == 0)
        try await moving.value
        let destination = operation == "quarantine" ? f.quarantine : f.active
        #expect((try? Data(contentsOf: destination)) == f.bytes)
        let inventory = try await store.inventory()
        #expect(inventory.active.count + inventory.quarantined.count == 1)
    }

    private func waitForFileProbe(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func expectFileOperationWaits(_ probe: AttachmentFileProbe) async throws {
        try await waitForFileProbe { probe.hasAttempted }
        let deadline = ContinuousClock.now + .milliseconds(100)
        while !probe.hasFinished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!probe.hasFinished)
        #expect(!probe.hasValidatedDuplicate)
    }

    private func coordinationFixture() throws -> (sandbox: URL, root: URL, metadata: AttachmentMetadata, bytes: Data, active: URL, quarantine: URL) {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let root = sandbox.appending(path: "blobs"), bytes = Data("One CAS root must coordinate every destructive operation".utf8)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let metadata = AttachmentMetadata(id: id, filename: "parallel.txt", mimeType: "text/plain", byteCount: Int64(bytes.count), kind: .document)
        let active = root.appending(path: String(id.prefix(2))).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(id.prefix(2))).appending(path: id)
        for url in [active, quarantine] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        return (sandbox, root, metadata, bytes, active, quarantine)
    }

    @Test(arguments: ["quarantine", "restore"],
        ["duplicate", "destination-corrupt", "destination-truncated", "destination-tail", "source-corrupt",
         "source-only-corrupt", "move", "already-moved", "missing", "empty", "chunked", "oversized"])
    func transfersPreserveVerifiedCopies(operation: String, scenario: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let manager = FileManager.default, root = sandbox.appending(path: "blobs")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = scenario == "empty" ? Data() : Data(repeating: 42,
            count: scenario == "chunked" || scenario == "destination-tail" ? 256 * 1_024 + 1 : 61)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let metadata = AttachmentMetadata(id: id, filename: "copy.dat", mimeType: "application/octet-stream", byteCount: Int64(bytes.count), kind: .other)
        let active = root.appending(path: String(id.prefix(2))).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(id.prefix(2))).appending(path: id)
        let source = operation == "quarantine" ? active : quarantine
        let destination = operation == "quarantine" ? quarantine : active
        let hasSource = scenario != "already-moved" && scenario != "missing"
        let hasDestination = scenario == "duplicate" || scenario.hasPrefix("destination-") || scenario == "source-corrupt" || scenario == "already-moved"
        var sourceBytes = bytes, destinationBytes = bytes
        if scenario == "source-corrupt" || scenario == "source-only-corrupt" { sourceBytes[0] ^= 0xff }
        if scenario == "destination-corrupt" { destinationBytes[0] ^= 0xff }
        if scenario == "destination-truncated" { destinationBytes.removeLast() }
        if scenario == "destination-tail" { destinationBytes[destinationBytes.count - 1] ^= 0xff }
        if hasSource {
            try manager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sourceBytes.write(to: source)
            if scenario == "oversized" {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(AttachmentLimits.videoBytes + 1))
            }
        }
        if hasDestination {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try destinationBytes.write(to: destination)
        }
        let store = AttachmentStore(rootURL: root)
        let rejects = scenario.hasPrefix("destination-") || scenario == "source-only-corrupt" || scenario == "oversized" || scenario == "missing"
        do {
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
            if rejects { Issue.record("Transfer discarded unverified CAS content: \(operation), \(scenario)") }
        } catch {
            #expect(rejects)
            #expect(error as? AttachmentStoreError == (scenario == "missing" ? .missing(id) : .corrupt(id)))
        }
        if rejects {
            #expect(manager.fileExists(atPath: source.path) == hasSource)
            #expect(manager.fileExists(atPath: destination.path) == hasDestination)
            if hasSource {
                if scenario == "oversized" {
                    #expect((try? manager.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value == AttachmentLimits.videoBytes + 1)
                } else { #expect((try? Data(contentsOf: source)) == sourceBytes) }
            }
            if hasDestination { #expect((try? Data(contentsOf: destination)) == destinationBytes) }
        } else {
            #expect(!manager.fileExists(atPath: source.path))
            #expect(try Data(contentsOf: destination) == bytes)
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
            let reopened = AttachmentStore(rootURL: root)
            try await reopened.restore(id: id)
            #expect(try await reopened.data(for: metadata) == bytes)
        }
    }

    @Test(arguments: ["quarantine", "restore"],
        ["source-link", "destination-link", "source-shard-link", "destination-shard-link", "root-link", "quarantine-link",
         "source-fifo", "destination-fifo", "source-directory", "destination-directory"])
    func transfersRejectUnsafePathsWithoutChangingCopies(operation: String, replacement: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let manager = FileManager.default, root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside")
        let bytes = Data("The transfer must stay inside its pinned CAS directories".utf8)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), prefix = String(id.prefix(2))
        let active = root.appending(path: prefix).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: prefix).appending(path: id)
        let source = operation == "quarantine" ? active : quarantine
        let destination = operation == "quarantine" ? quarantine : active
        for path in [source, destination] {
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: path)
        }
        let protected = [outside.appending(path: "payload"), outside.appending(path: id),
            outside.appending(path: prefix).appending(path: id), outside.appending(path: "quarantine").appending(path: prefix).appending(path: id)]
        for path in protected {
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: path)
        }
        if replacement.hasPrefix("source-") { try manager.removeItem(at: destination) }
        let leaf = replacement.hasPrefix("source-") ? source : destination
        if replacement == "root-link" || replacement == "quarantine-link" {
            let path = replacement == "root-link" ? root : root.appending(path: "quarantine")
            try manager.removeItem(at: path)
            try manager.createSymbolicLink(at: path, withDestinationURL: outside)
        } else if replacement.hasSuffix("shard-link") {
            try manager.removeItem(at: leaf.deletingLastPathComponent())
            try manager.createSymbolicLink(at: leaf.deletingLastPathComponent(), withDestinationURL: outside)
        } else {
            try manager.removeItem(at: leaf)
            if replacement.hasSuffix("link") { try manager.createSymbolicLink(at: leaf, withDestinationURL: protected[0]) }
            else if replacement.hasSuffix("fifo") { try #require(mkfifo(leaf.path, 0o600) == 0) }
            else { try manager.createDirectory(at: leaf, withIntermediateDirectories: false) }
        }
        let sourceIdentity = transferFileIdentity(source), destinationIdentity = transferFileIdentity(destination)
        let outsideNames = try manager.subpathsOfDirectory(atPath: outside.path).sorted()
        let store = AttachmentStore(rootURL: root)
        await #expect(throws: AttachmentStoreError.corrupt(id)) {
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
        }
        #expect(transferFileIdentity(source) == sourceIdentity)
        #expect(transferFileIdentity(destination) == destinationIdentity)
        #expect(try manager.subpathsOfDirectory(atPath: outside.path).sorted() == outsideNames)
        for path in protected { #expect((try? Data(contentsOf: path)) == bytes) }
    }

    private func transferFileIdentity(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return "\(info.st_mode):\(info.st_ino):\(info.st_size)"
    }

    @Test func contentAddressedRoundTripAndDeduplication() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "notes.txt")
        let bytes = Data("native Swift attachment".utf8)
        try bytes.write(to: source)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs", directoryHint: .isDirectory))

        let first = try await store.ingest(fileURL: source)
        let second = try await store.ingest(fileURL: source)

        #expect(first.id == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(first.id == second.id)
        #expect(first.mimeType == "text/plain")
        #expect(first.kind == .document)
        #expect(try await store.data(for: first) == bytes)
    }

    @Test func rejectsOversizedRegularAttachmentBeforeCopying() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "large.txt")
        let handle = FileHandle(forWritingAtPath: source.path) ?? {
            FileManager.default.createFile(atPath: source.path, contents: nil)
            return FileHandle(forWritingAtPath: source.path)!
        }()
        try handle.truncate(atOffset: UInt64(AttachmentLimits.regularBytes + 1))
        try handle.close()
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.ingest(fileURL: source)
        }
    }

    @Test func rejectsSymlinkAndCorruptIdentifier() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "source.txt")
        let link = sandbox.appending(path: "link.txt")
        try Data("x".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.ingest(fileURL: link)
        }
        let invalid = AttachmentMetadata(id: "../escape", filename: "x", mimeType: "text/plain", byteCount: 1, kind: .document)
        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.data(for: invalid)
        }
    }

    @Test func ingestsReceivedDataWithTrimmedMetadataAndContentAddressedDeduplication() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data("downloaded channel attachment".utf8)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs", directoryHint: .isDirectory))

        let first = try await store.ingest(
            data: bytes,
            filename: "  photo.PNG  ",
            declaredMIMEType: "  image/png  "
        )
        let second = try await store.ingest(
            data: bytes,
            filename: "photo.PNG",
            declaredMIMEType: "image/png"
        )

        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(first.id == digest)
        #expect(second.id == first.id)
        #expect(second.filename == first.filename)
        #expect(second.mimeType == first.mimeType)
        #expect(second.byteCount == first.byteCount)
        #expect(second.kind == first.kind)
        #expect(first.filename == "photo.PNG")
        #expect(first.mimeType == "image/png")
        #expect(first.byteCount == Int64(bytes.count))
        #expect(first.kind == .image)
        #expect(try await store.data(for: first) == bytes)

        let entries = try FileManager.default.contentsOfDirectory(atPath: sandbox.appending(path: "blobs").path)
        #expect(entries == [String(digest.prefix(2))])
        let blobs = try FileManager.default.contentsOfDirectory(
            atPath: sandbox.appending(path: "blobs").appending(path: String(digest.prefix(2))).path
        )
        #expect(blobs == [digest])
    }

    @Test func receivedDataRejectsUnsafeNamesMissingMIMEAndOversizePayloads() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        for filename in ["", "../escape.txt", "/absolute.txt", "folder/child.txt", "C:\\absolute.txt", "line\u{0000}break.txt"] {
            await #expect(throws: AttachmentStoreError.invalidFilename) {
                _ = try await store.ingest(data: Data("x".utf8), filename: filename, declaredMIMEType: "text/plain")
            }
        }

        await #expect(throws: AttachmentStoreError.corrupt("missing-mime-type")) {
            _ = try await store.ingest(data: Data("x".utf8), filename: "note.txt", declaredMIMEType: "  \n")
        }

        let oversized = Data(repeating: 0, count: Int(AttachmentLimits.regularBytes + 1))
        await #expect(throws: AttachmentStoreError.tooLarge(
            filename: "large.txt", limitBytes: AttachmentLimits.regularBytes
        )) {
            _ = try await store.ingest(data: oversized, filename: "large.txt", declaredMIMEType: "text/plain")
        }
        #expect(!FileManager.default.fileExists(atPath: sandbox.appending(path: "blobs").path))
    }
}
