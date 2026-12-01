import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers
import FiliconDomain

public enum AttachmentStoreError: LocalizedError, Equatable, Sendable {
    case notRegularFile
    case invalidFilename
    case tooLarge(filename: String, limitBytes: Int64)
    case missing(String)
    case corrupt(String)

    public var errorDescription: String? {
        switch self {
        case .notRegularFile:
            "Only direct regular files can be attached."
        case .invalidFilename:
            "The attachment filename is invalid."
        case .tooLarge(let filename, let limit):
            "\(filename) is too large to attach (maximum \(limit / 1_024 / 1_024) MB)."
        case .missing(let id):
            "Attachment \(id) is missing."
        case .corrupt(let id):
            "Attachment \(id) failed its integrity check."
        }
    }
}

public struct AttachmentStoreInventory: Sendable, Equatable {
    public let active: [String: Int64]
    public let quarantined: [String: Int64]
    public let temporaryFiles: [URL]

    public init(active: [String: Int64], quarantined: [String: Int64], temporaryFiles: [URL]) {
        self.active = active
        self.quarantined = quarantined
        self.temporaryFiles = temporaryFiles
    }
}

/// Content-addressed attachment storage rooted in Application Support.
///
/// Callers retain only `AttachmentMetadata`; source paths never enter a
/// transcript. Bytes are copied and hashed in one pass into a same-volume
/// temporary file, then atomically renamed to their SHA-256 identity.
public actor AttachmentStore {
    nonisolated let rootURL: URL
    private let fileManager: FileManager
    private let installCheckpoint: @Sendable () -> Void

    public init(rootURL: URL, fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.installCheckpoint = {}
    }

    init(rootURL: URL, fileManager: FileManager = .default, installCheckpoint: @escaping @Sendable () -> Void) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.installCheckpoint = installCheckpoint
    }

    public static func defaultURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Filicon", directoryHint: .isDirectory)
            .appending(path: "attachments", directoryHint: .isDirectory)
    }

    public func ingest(fileURL: URL, declaredMIMEType: String? = nil) throws -> AttachmentMetadata {
        guard fileURL.isFileURL else { throw AttachmentStoreError.notRegularFile }
        let filename = fileURL.lastPathComponent
        guard Self.isSafeFilename(filename) else { throw AttachmentStoreError.invalidFilename }
        let cleanMIME = try Self.validatedMIMEType(declaredMIMEType)
        let limit = AttachmentLimits.byteLimit(filename: filename, mimeType: cleanMIME)
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let inputFD = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inputFD >= 0 else { throw AttachmentStoreError.notRegularFile }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(inputFD, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 0 else {
            throw AttachmentStoreError.notRegularFile
        }
        if before.st_size > limit {
            throw AttachmentStoreError.tooLarge(filename: filename, limitBytes: limit)
        }

        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try validateRootDirectory()
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { close(root) }
        let name = ".ingest-\(UUID().uuidString)"
        let outputFD = openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw AttachmentStoreError.corrupt("cannot-create-temporary") }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close(); unlinkat(root, name, 0) }

        var hasher = SHA256()
        var byteCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            let read = try autoreleasepool { () throws -> Int in
                let chunk = try input.read(upToCount: 256 * 1_024) ?? Data()
                guard !chunk.isEmpty else { return 0 }
                byteCount += Int64(chunk.count)
                guard byteCount <= limit else {
                    throw AttachmentStoreError.tooLarge(filename: filename, limitBytes: limit)
                }
                hasher.update(data: chunk)
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            if read == 0 { break }
        }
        var after = stat()
        guard fstat(inputFD, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size, byteCount == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
            throw AttachmentStoreError.corrupt("source-changed")
        }
        try output.synchronize()

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let shard = String(digest.prefix(2))
        guard mkdirat(root, shard, 0o700) == 0 || errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-create-shard") }
        let directory = openat(root, shard, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AttachmentStoreError.corrupt("unsafe-prefix-directory") }
        defer { close(directory) }
        var existing = stat()
        if fstatat(directory, digest, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            try validateCASBlob(id: digest, expectedBytes: byteCount, quarantined: false)
        } else {
            guard errno == ENOENT else { throw AttachmentStoreError.corrupt(digest) }
            try Task.checkCancellation()
            if renameatx_np(root, name, directory, digest, UInt32(RENAME_EXCL)) != 0 {
                guard errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-install-blob") }
                try validateCASBlob(id: digest, expectedBytes: byteCount, quarantined: false)
            } else { installCheckpoint() }
            guard fsync(directory) == 0, fsync(root) == 0 else { throw AttachmentStoreError.corrupt("cannot-sync-shard") }
        }

        let mimeType = cleanMIME
            ?? UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
            ?? "application/octet-stream"
        return AttachmentMetadata(
            id: digest,
            filename: filename,
            mimeType: mimeType,
            byteCount: byteCount,
            kind: Self.kind(for: mimeType)
        )
    }

    /// Stores already-received bytes using the same content-addressed layout.
    /// This is used by authenticated channel downloads after the connector has
    /// applied its own origin, type, and 25 MB transport limits.
    public func ingest(data: Data, filename: String, declaredMIMEType: String,
                       preservingFilename: Bool = false) throws -> AttachmentMetadata {
        try ingest(data: data, filename: filename, declaredMIMEType: declaredMIMEType,
            preservingFilename: preservingFilename, reuseQuarantined: false)
    }

    func ingestForLifecycle(data: Data, filename: String, declaredMIMEType: String,
                            preservingFilename: Bool = false) throws -> AttachmentMetadata {
        try ingest(data: data, filename: filename, declaredMIMEType: declaredMIMEType,
            preservingFilename: preservingFilename, reuseQuarantined: true)
    }

    private func ingest(data: Data, filename: String, declaredMIMEType: String,
                        preservingFilename: Bool, reuseQuarantined: Bool) throws -> AttachmentMetadata {
        let cleanName = preservingFilename ? filename : filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeFilename(cleanName) else {
            throw AttachmentStoreError.invalidFilename
        }
        let mimeType = try Self.validatedMIMEType(declaredMIMEType)
        guard let mimeType else { throw AttachmentStoreError.corrupt("missing-mime-type") }
        let limit = AttachmentLimits.byteLimit(filename: cleanName, mimeType: mimeType)
        guard Int64(data.count) <= limit else {
            throw AttachmentStoreError.tooLarge(filename: cleanName, limitBytes: limit)
        }
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try validateRootDirectory()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if reuseQuarantined { try restoreQuarantinedIfMatching(id: digest, expected: data) }
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { close(root) }
        let shard = String(digest.prefix(2))
        guard mkdirat(root, shard, 0o700) == 0 || errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-create-shard") }
        let directory = openat(root, shard, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AttachmentStoreError.corrupt("unsafe-prefix-directory") }
        defer { close(directory) }
        func verifyExisting() throws {
            let descriptor = openat(directory, digest, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw AttachmentStoreError.corrupt(digest) }
            try verifyFileContents(descriptor: descriptor, id: digest, expected: data)
        }
        var info = stat()
        if fstatat(directory, digest, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            try verifyExisting()
        } else {
            guard errno == ENOENT else { throw AttachmentStoreError.corrupt(digest) }
            let name = ".ingest-data-\(UUID().uuidString)"
            let temporary = rootURL.appending(path: name)
            defer { unlinkat(root, name, 0) }
            try data.write(to: temporary, options: [.atomic, .completeFileProtectionUnlessOpen])
            let descriptor = openat(root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw AttachmentStoreError.corrupt("unsafe-temporary-file") }
            defer { close(descriptor) }
            var temporaryInfo = stat()
            guard fstat(descriptor, &temporaryInfo) == 0, (temporaryInfo.st_mode & S_IFMT) == S_IFREG,
                  temporaryInfo.st_nlink == 1, temporaryInfo.st_size == data.count, fsync(descriptor) == 0 else {
                throw AttachmentStoreError.corrupt("unsafe-temporary-file")
            }
            try Task.checkCancellation()
            if renameatx_np(root, name, directory, digest, UInt32(RENAME_EXCL)) != 0 {
                guard errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-install-blob") }
                try verifyExisting()
            } else { installCheckpoint() }
            guard fsync(directory) == 0, fsync(root) == 0 else { throw AttachmentStoreError.corrupt("cannot-sync-shard") }
        }
        return AttachmentMetadata(
            id: digest,
            filename: cleanName,
            mimeType: mimeType,
            byteCount: Int64(data.count),
            kind: Self.kind(for: mimeType)
        )
    }

    public func data(for metadata: AttachmentMetadata) throws -> Data {
        try validateIdentifier(metadata.id)
        let url = blobURL(id: metadata.id)
        let values: URLResourceValues
        do { values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) }
        catch { throw AttachmentStoreError.missing(metadata.id) }
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AttachmentStoreError.corrupt(metadata.id) }
        let limit = AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType)
        guard metadata.byteCount >= 0, metadata.byteCount <= limit,
              values.fileSize.map(Int64.init) == metadata.byteCount else { throw AttachmentStoreError.corrupt(metadata.id) }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == metadata.id, Int64(data.count) == metadata.byteCount else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        return data
    }

    /// Reads a captured channel payload by identity, never by its source URL.
    /// Pin the root/shard/blob descriptors so replacing a path with a symlink
    /// between validation and read cannot redirect this operation.
    public func channelPublicationData(for metadata: AttachmentMetadata) throws -> Data {
        try descriptorPinnedData(for: metadata, maximumBytes: 25 * 1_024 * 1_024)
    }

    /// Validate recovered staged bytes using bounded memory and pinned file
    /// descriptors. An altered or replaced blob must never become a draft.
    public func validateDraftBlob(for metadata: AttachmentMetadata) throws {
        try validateExistingBlob(for: metadata, quarantined: false)
    }

    /// Validate the copy which restore will promote before indexing a new owner.
    /// The caller holds the lifecycle lock for the entire validation and commit.
    func validateExistingBlob(for metadata: AttachmentMetadata, quarantined: Bool) throws {
        try validateIdentifier(metadata.id)
        guard Self.isSafeFilename(metadata.filename), metadata.byteCount >= 0,
              metadata.byteCount <= AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType) else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        try validateCASBlob(id: metadata.id, expectedBytes: metadata.byteCount, quarantined: quarantined)
    }

    private func validateCASBlob(id: String, expectedBytes: Int64?, quarantined: Bool,
                                 allowCancellation: Bool = true) throws {
        try validateIdentifier(id)
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.missing(id) }
        defer { close(root) }
        let base: Int32
        if quarantined {
            base = openat(root, "quarantine", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard base >= 0 else { throw AttachmentStoreError.corrupt(id) }
        } else { base = root }
        defer { if quarantined { close(base) } }
        let directory = openat(base, String(id.prefix(2)), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AttachmentStoreError.corrupt(id) }
        defer { close(directory) }
        let descriptor = openat(directory, id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AttachmentStoreError.missing(id) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_nlink == 1, before.st_size >= 0, before.st_size <= AttachmentLimits.videoBytes,
              expectedBytes.map({ $0 == before.st_size }) ?? true else { throw AttachmentStoreError.corrupt(id) }
        var hash = SHA256(), count: Int64 = 0
        while true {
            if allowCancellation { try Task.checkCancellation() }
            let read = try autoreleasepool { () throws -> Int in
                let chunk = try handle.read(upToCount: 256 * 1_024) ?? Data()
                guard !chunk.isEmpty else { return 0 }
                count += Int64(chunk.count)
                guard count <= before.st_size else { throw AttachmentStoreError.corrupt(id) }
                hash.update(data: chunk)
                return chunk.count
            }
            if read == 0 { break }
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec,
              count == before.st_size,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == id else {
            throw AttachmentStoreError.corrupt(id)
        }
    }

    /// Takes ownership of the descriptor. Compare in fixed-size chunks so a
    /// previously installed large attachment does not require a second full
    /// in-memory copy of the reviewed bytes.
    private func verifyFileContents(descriptor: Int32, id: String, expected: Data) throws {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG,
              before.st_nlink == 1, before.st_size == Int64(expected.count) else {
            throw AttachmentStoreError.corrupt(id)
        }
        var offset = 0
        while offset < expected.count {
            try Task.checkCancellation()
            let length = try autoreleasepool { () throws -> Int in
                let chunk = try handle.read(upToCount: min(256 * 1_024, expected.count - offset)) ?? Data()
                guard !chunk.isEmpty, chunk.count <= expected.count - offset else { throw AttachmentStoreError.corrupt(id) }
                let matches = expected.withUnsafeBytes { expectedBytes in
                    chunk.withUnsafeBytes { chunkBytes in
                        memcmp(expectedBytes.baseAddress!.advanced(by: offset), chunkBytes.baseAddress!, chunkBytes.count) == 0
                    }
                }
                guard matches else { throw AttachmentStoreError.corrupt(id) }
                return chunk.count
            }
            offset += length
        }
        guard (try handle.read(upToCount: 1) ?? Data()).isEmpty else { throw AttachmentStoreError.corrupt(id) }
        var after = stat()
        guard fstat(descriptor, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_nlink == before.st_nlink, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw AttachmentStoreError.corrupt(id) }
    }

    private func descriptorPinnedData(for metadata: AttachmentMetadata, maximumBytes: Int64) throws -> Data {
        try validateIdentifier(metadata.id)
        guard Self.isSafeFilename(metadata.filename), metadata.byteCount >= 0,
              metadata.byteCount <= min(maximumBytes,
                AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType)) else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.missing(metadata.id) }
        defer { close(root) }
        let directory = openat(root, String(metadata.id.prefix(2)), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AttachmentStoreError.corrupt(metadata.id) }
        defer { close(directory) }
        let descriptor = openat(directory, metadata.id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw AttachmentStoreError.missing(metadata.id) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size == metadata.byteCount else { throw AttachmentStoreError.corrupt(metadata.id) }
        let data = try handle.read(upToCount: Int(metadata.byteCount) + 1) ?? Data()
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard Int64(data.count) == metadata.byteCount, digest == metadata.id else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        return data
    }

    /// Installs the exact reviewed snapshot. Descriptor-relative creation never
    /// follows a shard/blob symlink and never overwrites an existing CAS entry.
    /// The caller must reserve quota before entering this synchronous operation.
    public func ingest(prepared: PreparedAgentPublicationFile, createdAt: Date,
        verifiedImageMIMEType: String? = nil) throws -> AttachmentMetadata {
        try ingest(prepared: prepared, createdAt: createdAt,
            verifiedImageMIMEType: verifiedImageMIMEType, reuseQuarantined: false)
    }

    func ingestForLifecycle(prepared: PreparedAgentPublicationFile, createdAt: Date,
                            verifiedImageMIMEType: String? = nil) throws -> AttachmentMetadata {
        try ingest(prepared: prepared, createdAt: createdAt,
            verifiedImageMIMEType: verifiedImageMIMEType, reuseQuarantined: true)
    }

    private func ingest(prepared: PreparedAgentPublicationFile, createdAt: Date,
                        verifiedImageMIMEType: String?, reuseQuarantined: Bool) throws -> AttachmentMetadata {
        let metadata = try Self.publicationMetadata(for: prepared, createdAt: createdAt,
            verifiedImageMIMEType: verifiedImageMIMEType)
        try Task.checkCancellation()
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        if reuseQuarantined { try restoreQuarantinedIfMatching(id: prepared.digest, expected: prepared.bytes) }
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { Darwin.close(root) }
        let shard = String(prepared.digest.prefix(2))
        guard mkdirat(root, shard, 0o700) == 0 || errno == EEXIST else {
            throw AttachmentStoreError.corrupt("cannot-create-shard")
        }
        let directory = openat(root, shard, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw AttachmentStoreError.corrupt("unsafe-prefix-directory") }
        defer { Darwin.close(directory) }

        func verifyExisting() throws {
            let descriptor = openat(directory, prepared.digest, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw AttachmentStoreError.corrupt(prepared.digest) }
            try verifyFileContents(descriptor: descriptor, id: prepared.digest, expected: prepared.bytes)
        }
        var info = stat()
        if fstatat(directory, prepared.digest, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            try verifyExisting()
        } else {
            guard errno == ENOENT else { throw AttachmentStoreError.corrupt(prepared.digest) }
            let name = ".ingest-publication-\(UUID().uuidString)"
            let descriptor = openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw AttachmentStoreError.corrupt("cannot-create-temporary") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close(); unlinkat(root, name, 0) }
            try handle.write(contentsOf: prepared.bytes)
            try handle.synchronize()
            try Task.checkCancellation()
            // Exclusive rename installs one link atomically without replacing a winner.
            if renameatx_np(root, name, directory, prepared.digest, UInt32(RENAME_EXCL)) != 0 {
                guard errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-install-blob") }
                try verifyExisting()
            } else { installCheckpoint() }
            guard fsync(directory) == 0, fsync(root) == 0 else { throw AttachmentStoreError.corrupt("cannot-sync-shard") }
        }
        return metadata
    }

    /// Pure projection used both before human review and during CAS install.
    /// No source pathname is reopened and no byte is stored by this method.
    public nonisolated static func publicationMetadata(for prepared: PreparedAgentPublicationFile,
        createdAt: Date, verifiedImageMIMEType: String? = nil) throws -> AttachmentMetadata {
        try Task.checkCancellation()
        let ext = (prepared.filename as NSString).pathExtension.lowercased()
        let inferred = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        // Never promote active document formats or unverified image bytes into
        // an inline renderer merely because their filename has an extension.
        let mime: String
        if let verifiedImageMIMEType {
            guard try AgentImageStore.validatePublishedImage(prepared.bytes) == verifiedImageMIMEType else {
                throw AttachmentStoreError.corrupt("invalid-image-type")
            }
            mime = verifiedImageMIMEType
        } else if inferred.hasPrefix("image/") || ["avif", "ico", "svg"].contains(ext) {
            do {
                mime = try RemoteAttachmentImagePreparation.metadata(for: prepared.bytes,
                    filename: prepared.filename, createdAt: createdAt).mimeType
            } catch is RemoteAttachmentImageError { mime = "application/octet-stream" }
        } else if ["text/html", "application/xhtml+xml"].contains(inferred) {
            mime = "application/octet-stream"
        } else { mime = inferred }
        let limit = AttachmentLimits.byteLimit(filename: prepared.filename, mimeType: mime)
        guard Int64(prepared.bytes.count) <= limit else {
            throw AttachmentStoreError.tooLarge(filename: prepared.filename, limitBytes: limit)
        }
        return .init(id: prepared.digest, filename: prepared.filename, mimeType: mime,
            byteCount: Int64(prepared.bytes.count), kind: Self.kind(for: mime), createdAt: createdAt)
    }

    public func remove(id: String) throws {
        try validateIdentifier(id)
        let url = blobURL(id: id)
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    public func containsActive(id: String) throws -> Bool {
        try validateIdentifier(id)
        return try isSafeRegularFile(blobURL(id: id))
    }

    public func containsQuarantined(id: String) throws -> Bool {
        try validateIdentifier(id)
        return try isSafeRegularFile(quarantineURL(id: id))
    }

    /// Idempotently moves a blob out of the readable CAS namespace.
    public func quarantine(id: String) throws {
        try validateIdentifier(id)
        let source = blobURL(id: id)
        let destination = quarantineURL(id: id)
        if try isSafeRegularFile(destination) {
            try removeVerifiedDuplicate(at: source, id: id)
            return
        }
        guard try isSafeRegularFile(source) else { throw AttachmentStoreError.missing(id) }
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: source, to: destination)
    }

    /// Idempotently restores a quarantined blob when a reference reappears.
    public func restore(id: String) throws {
        try validateIdentifier(id)
        let source = quarantineURL(id: id)
        let destination = blobURL(id: id)
        if try isSafeRegularFile(destination) {
            try removeVerifiedDuplicate(at: source, id: id)
            return
        }
        guard try isSafeRegularFile(source) else { throw AttachmentStoreError.missing(id) }
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: source, to: destination)
    }

    /// When both namespaces contain an entry, never discard either until
    /// both are direct regular files whose bytes match their CAS identity.
    private func removeVerifiedDuplicate(at source: URL, id: String) throws {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw AttachmentStoreError.corrupt(id) }
        // Quarantine/restore are also used by cancellation cleanup. Once a
        // transition starts, finish validating without abandoning that cleanup.
        try validateCASBlob(id: id, expectedBytes: nil, quarantined: false, allowCancellation: false)
        try validateCASBlob(id: id, expectedBytes: nil, quarantined: true, allowCancellation: false)
        try fileManager.removeItem(at: source)
    }

    public func deleteQuarantined(id: String) throws {
        try validateIdentifier(id)
        let url = quarantineURL(id: id)
        guard fileManager.fileExists(atPath: url.path) else { return }
        guard try isSafeRegularFile(url) else { throw AttachmentStoreError.corrupt(id) }
        try fileManager.removeItem(at: url)
    }

    public func inventory() throws -> AttachmentStoreInventory {
        var active: [String: Int64] = [:]
        var quarantined: [String: Int64] = [:]
        var temporary: [URL] = []
        guard fileManager.fileExists(atPath: rootURL.path) else {
            return .init(active: active, quarantined: quarantined, temporaryFiles: temporary)
        }
        try validateRootDirectory()
        let rootEntries = try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        for entry in rootEntries {
            if entry.lastPathComponent.hasPrefix(".ingest-") || entry.lastPathComponent.hasPrefix(".ingest-data-") {
                temporary.append(entry); continue
            }
            if entry.lastPathComponent == "quarantine" {
                try scanCASDirectory(entry, into: &quarantined)
            } else if entry.lastPathComponent.count == 2 {
                try scanPrefixDirectory(entry, into: &active)
            }
        }
        return .init(active: active, quarantined: quarantined, temporaryFiles: temporary)
    }

    public func removeTemporaryFile(_ url: URL) throws {
        let standardizedRoot = rootURL.standardizedFileURL.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(standardizedRoot),
              (url.lastPathComponent.hasPrefix(".ingest-") || url.lastPathComponent.hasPrefix(".ingest-data-")) else {
            throw AttachmentStoreError.corrupt("unsafe-temporary-path")
        }
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    private func blobURL(id: String) -> URL {
        rootURL.appending(path: String(id.prefix(2)), directoryHint: .isDirectory).appending(path: id)
    }

    private func quarantineURL(id: String) -> URL {
        rootURL.appending(path: "quarantine", directoryHint: .isDirectory)
            .appending(path: String(id.prefix(2)), directoryHint: .isDirectory)
            .appending(path: id)
    }

    /// Called only while the attachment lifecycle lock is held. Reuse an
    /// existing quarantined copy instead of creating an unaccounted second
    /// physical file. Never promote a corrupt or unsafe quarantined file.
    private func restoreQuarantinedIfMatching(id: String, expected: Data) throws {
        try validateIdentifier(id)
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { close(root) }
        let quarantine = openat(root, "quarantine", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if quarantine < 0 {
            if errno == ENOENT { return }
            throw AttachmentStoreError.corrupt("unsafe-quarantine-directory")
        }
        defer { close(quarantine) }
        let shard = openat(quarantine, String(id.prefix(2)), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if shard < 0 {
            if errno == ENOENT { return }
            throw AttachmentStoreError.corrupt("unsafe-quarantine-directory")
        }
        defer { close(shard) }
        let descriptor = openat(shard, id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return }
            throw AttachmentStoreError.corrupt(id)
        }
        try verifyFileContents(descriptor: descriptor, id: id, expected: expected)
        let activeShard = openat(root, String(id.prefix(2)), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if activeShard < 0 {
            guard errno == ENOENT else { throw AttachmentStoreError.corrupt("unsafe-prefix-directory") }
        } else {
            defer { close(activeShard) }
            let active = openat(activeShard, id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if active < 0 {
                guard errno == ENOENT else { throw AttachmentStoreError.corrupt(id) }
            } else {
                try verifyFileContents(descriptor: active, id: id, expected: expected)
            }
        }
        try restore(id: id)
    }

    private func isSafeRegularFile(_ url: URL) throws -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw AttachmentStoreError.corrupt(url.lastPathComponent) }
        return values.isRegularFile == true
    }

    private func scanCASDirectory(_ directory: URL, into result: inout [String: Int64]) throws {
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true else {
            throw AttachmentStoreError.corrupt("unsafe-quarantine-directory")
        }
        let prefixes = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        for prefix in prefixes where prefix.lastPathComponent.count == 2 { try scanPrefixDirectory(prefix, into: &result) }
    }

    private func scanPrefixDirectory(_ directory: URL, into result: inout [String: Int64]) throws {
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true else {
            throw AttachmentStoreError.corrupt("unsafe-prefix-directory")
        }
        let entries = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        for entry in entries {
            let id = entry.lastPathComponent
            guard id.count == 64, id.hasPrefix(directory.lastPathComponent),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isSymbolicLink != true else { throw AttachmentStoreError.corrupt(id) }
            guard values.isRegularFile == true, let size = values.fileSize else { continue }
            result[id] = Int64(size)
        }
    }

    private func validateIdentifier(_ id: String) throws {
        let valid = id.count == 64 && id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
        if !valid { throw AttachmentStoreError.corrupt(id) }
    }

    private static func kind(for mimeType: String) -> AttachmentKind {
        if mimeType.hasPrefix("image/") { return .image }
        if mimeType.hasPrefix("video/") { return .video }
        if mimeType.hasPrefix("audio/") { return .audio }
        if mimeType.hasPrefix("text/") || mimeType == "application/pdf" { return .document }
        return .other
    }


    private static func isSafeFilename(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.count <= 255 && value == URL(fileURLWithPath: value).lastPathComponent
            && !value.contains("/") && !value.contains("\\")
            && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7f }
    }

    private static func validatedMIMEType(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        guard clean.utf8.count <= 255, clean.contains("/"),
              clean.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value < 0x7f }) else {
            throw AttachmentStoreError.corrupt("invalid-mime-type")
        }
        return clean
    }

    private func validateRootDirectory() throws {
        let values = try rootURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw AttachmentStoreError.corrupt("unsafe-root-directory")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
