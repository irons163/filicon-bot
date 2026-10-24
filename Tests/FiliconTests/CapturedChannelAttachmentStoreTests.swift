import CryptoKit
import CustomDump
import Darwin
import Foundation
import Testing
import FiliconAppServices
import FiliconDomain

@Suite("Captured channel attachment reads", .timeLimit(.minutes(1)))
struct CapturedChannelAttachmentStoreTests {
    @Test(arguments: ["attachment", "channel"], ["parent", "root", "shard", "blob"])
    func readersPreserveAccessErrorsAndRecover(reader: String, boundary: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "attachment-read-access-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let parent = sandbox.appending(path: "parent"), root = parent.appending(path: "blobs")
        let store = AttachmentStore(rootURL: root), bytes = Data("Access errors must not mean missing content".utf8)
        let metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "report.txt"), createdAt: .now)
        let shard = root.appending(path: String(metadata.id.prefix(2))), blob = shard.appending(path: metadata.id)
        let target = boundary == "parent" ? parent : boundary == "root" ? root : boundary == "shard" ? shard : blob
        let before = try await store.inventory()
        defer { chmod(target.path, boundary == "blob" ? 0o600 : 0o700) }
        try #require(chmod(target.path, 0) == 0)
        do {
            if reader == "attachment" { _ = try await store.data(for: metadata) }
            else { _ = try await store.channelPublicationData(for: metadata) }
            Issue.record("Reader accepted inaccessible attachment")
        } catch { #expect((error as? POSIXError)?.code == .EACCES) }
        try #require(chmod(target.path, boundary == "blob" ? 0o600 : 0o700) == 0)
        let result = reader == "attachment" ? try await store.data(for: metadata) : try await store.channelPublicationData(for: metadata)
        #expect(result == bytes)
        #expect(try await store.inventory() == before)
    }

    @Test(arguments: ["attachment", "channel"], ["root", "shard", "blob"])
    func readersReportMissingOnlyForAbsentPaths(reader: String, boundary: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "attachment-read-missing-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), store = AttachmentStore(rootURL: root)
        let metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: Data("Absent attachment".utf8), filename: "report.txt"), createdAt: .now)
        let shard = root.appending(path: String(metadata.id.prefix(2))), blob = shard.appending(path: metadata.id)
        try FileManager.default.removeItem(at: boundary == "root" ? root : boundary == "shard" ? shard : blob)
        await #expect(throws: AttachmentStoreError.missing(metadata.id)) {
            if reader == "attachment" { _ = try await store.data(for: metadata) }
            else { _ = try await store.channelPublicationData(for: metadata) }
        }
    }

    @Test(arguments: [Data(), Data("Exact captured report".utf8)])
    func readsOnlyCapturedIdentityWithoutReopeningTheSource(bytes: Data) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "captured-channel-cas-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(rootURL: root.appending(path: "blobs"))
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "report.txt")
        let metadata = try await store.ingest(prepared: prepared, createdAt: Date(timeIntervalSince1970: 100))
        let source = root.appending(path: "report.txt")
        try Data("Not approved, never read".utf8).write(to: source)
        let inventory = try await store.inventory()
        let captured = try await store.channelPublicationData(for: metadata), after = try await store.inventory()
        expectNoDifference(captured, bytes)
        expectNoDifference(after, inventory)
        expectNoDifference(try Data(contentsOf: source), Data("Not approved, never read".utf8))
    }

    @Test(arguments: ["attachment", "channel"],
        ["invalid-id", "uppercase-id", "unsafe-name", "negative-size", "oversize", "wrong-size", "wrong-hash", "root-link", "shard-link", "blob-link", "fifo", "directory", "missing"])
    func rejectsMalformedMetadataAndUnsafeCapturedPaths(reader: String, mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "captured-channel-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("Immutable captured bytes".utf8)
        let storeRoot = root.appending(path: "blobs"), store = AttachmentStore(rootURL: storeRoot)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "report.txt")
        let original = try await store.ingest(prepared: prepared, createdAt: Date(timeIntervalSince1970: 100))
        let metadata = AttachmentMetadata(
            id: mode == "invalid-id" ? "../escape" : mode == "uppercase-id" ? original.id.uppercased() : original.id,
            filename: mode == "unsafe-name" ? "../report.txt" : original.filename,
            mimeType: original.mimeType,
            byteCount: mode == "negative-size" ? -1 : mode == "oversize" ? 25 * 1_024 * 1_024 + 1
                : mode == "wrong-size" ? original.byteCount + 1 : original.byteCount,
            kind: original.kind, createdAt: original.createdAt)
        let shard = storeRoot.appending(path: String(original.id.prefix(2))), blob = shard.appending(path: original.id)
        let outside = root.appending(path: "outside.txt")
        try bytes.write(to: outside)
        if mode == "root-link" || mode == "shard-link" {
            let target = mode == "root-link" ? storeRoot : shard
            let retained = root.appending(path: "retained")
            try FileManager.default.moveItem(at: target, to: retained)
            try FileManager.default.createSymbolicLink(at: target, withDestinationURL: retained)
        }
        if ["blob-link", "fifo", "directory", "missing"].contains(mode) {
            try FileManager.default.removeItem(at: blob)
            if mode == "blob-link" { try FileManager.default.createSymbolicLink(at: blob, withDestinationURL: outside) }
            if mode == "fifo" { #expect(mkfifo(blob.path, 0o600) == 0) }
            if mode == "directory" { try FileManager.default.createDirectory(at: blob, withIntermediateDirectories: false) }
        }
        if mode == "wrong-hash" { try Data(repeating: 120, count: bytes.count).write(to: blob) }
        await #expect(throws: AttachmentStoreError.self) {
            if reader == "attachment" { _ = try await store.data(for: metadata) }
            else { _ = try await store.channelPublicationData(for: metadata) }
        }
        expectNoDifference(try Data(contentsOf: outside), bytes)
    }
}
