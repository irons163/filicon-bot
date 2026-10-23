import CryptoKit
import Darwin
import Foundation
import Testing
import FiliconDomain
import FiliconAppServices

@Suite("Attachment store")
struct AttachmentTests {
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
