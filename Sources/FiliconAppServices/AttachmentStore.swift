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

public enum AttachmentStoreFaultPoint: String, Sendable {
    case beforeFileCoordination
    case afterDuplicateValidation
    case beforeTemporaryFileOpen
    case beforeTemporaryFileUnlink
    case afterTemporaryFileCreation
    case beforeTemporaryInstall
}

/// Content-addressed attachment storage rooted in Application Support.
///
/// Callers retain only `AttachmentMetadata`; source paths never enter a
/// transcript. Bytes are copied and hashed in one pass into a same-volume
/// temporary file, then atomically renamed to their SHA-256 identity.
public actor AttachmentStore {
    public typealias FaultInjector = @Sendable (AttachmentStoreFaultPoint) throws -> Void
    private nonisolated let rootURL: URL
    private nonisolated let injectFault: FaultInjector
    private let fileManager: FileManager

    public init(rootURL: URL, fileManager: FileManager = .default, faultInjector: @escaping FaultInjector = { _ in }) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.injectFault = faultInjector
    }

    public static func defaultURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Filicon", directoryHint: .isDirectory)
            .appending(path: "attachments", directoryHint: .isDirectory)
    }

    public func ingest(fileURL: URL, declaredMIMEType: String? = nil) throws -> AttachmentMetadata {
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AttachmentStoreError.notRegularFile
        }

        let filename = fileURL.lastPathComponent
        guard Self.isSafeFilename(filename) else { throw AttachmentStoreError.invalidFilename }
        let cleanMIME = try Self.validatedMIMEType(declaredMIMEType)
        let limit = AttachmentLimits.byteLimit(filename: filename, mimeType: cleanMIME)
        if let size = values.fileSize, Int64(size) > limit {
            throw AttachmentStoreError.tooLarge(filename: filename, limitBytes: limit)
        }

        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try validateRootDirectory()
        // Maintenance takes LOCK_EX. Keep this shared lock until the ingest
        // has installed its bytes and cleaned its temporary file, then close
        // it before Lifecycle starts the upload-index writer transaction.
        guard let root = try openCASRoot(id: "unsafe-root-directory") else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: "unsafe-root-directory", operation: LOCK_SH)
        let temporaryURL = rootURL.appending(path: ".ingest-\(UUID().uuidString)")
        guard fileManager.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var shouldRemoveTemporary = true
        defer { if shouldRemoveTemporary { try? fileManager.removeItem(at: temporaryURL) } }

        let input = try FileHandle(forReadingFrom: fileURL)
        let output = try FileHandle(forWritingTo: temporaryURL)
        defer {
            try? input.close()
            try? output.close()
        }
        try injectFault(.afterTemporaryFileCreation)

        var hasher = SHA256()
        var byteCount: Int64 = 0
        while true {
            let chunk = try input.read(upToCount: 256 * 1_024) ?? Data()
            if chunk.isEmpty { break }
            byteCount += Int64(chunk.count)
            guard byteCount <= limit else {
                throw AttachmentStoreError.tooLarge(filename: filename, limitBytes: limit)
            }
            hasher.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        try output.synchronize()
        try injectFault(.beforeTemporaryInstall)

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let directory = rootURL.appending(path: String(digest.prefix(2)), directoryHint: .isDirectory)
        let destination = directory.appending(path: digest)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) {
            guard try isSafeRegularFile(destination) else { throw AttachmentStoreError.corrupt(digest) }
            try fileManager.removeItem(at: temporaryURL)
            shouldRemoveTemporary = false
        } else {
            try fileManager.moveItem(at: temporaryURL, to: destination)
            shouldRemoveTemporary = false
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
    public func ingest(data: Data, filename: String, declaredMIMEType: String) throws -> AttachmentMetadata {
        let cleanName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard let root = try openCASRoot(id: "unsafe-root-directory") else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: "unsafe-root-directory", operation: LOCK_SH)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let directory = rootURL.appending(path: String(digest.prefix(2)), directoryHint: .isDirectory)
        let destination = directory.appending(path: digest)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) {
            guard try isSafeRegularFile(destination) else { throw AttachmentStoreError.corrupt(digest) }
        } else {
            let temporary = rootURL.appending(path: ".ingest-data-\(UUID().uuidString)")
            defer { try? fileManager.removeItem(at: temporary) }
            try data.write(to: temporary, options: [.atomic, .completeFileProtectionUnlessOpen])
            try injectFault(.beforeTemporaryInstall)
            do { try fileManager.moveItem(at: temporary, to: destination) }
            catch where fileManager.fileExists(atPath: destination.path) { /* another ingest won the CAS race */ }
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
        try readCASData(for: metadata,
            maximumByteCount: AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType))
    }

    /// Reads a captured channel payload by identity, never by its source URL.
    /// Pin the root/shard/blob descriptors so replacing a path with a symlink
    /// between validation and read cannot redirect this operation.
    public func channelPublicationData(for metadata: AttachmentMetadata) throws -> Data {
        try readCASData(for: metadata, maximumByteCount: min(25 * 1_024 * 1_024,
            AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType)))
    }

    private func readCASData(for metadata: AttachmentMetadata, maximumByteCount: Int64) throws -> Data {
        try validateIdentifier(metadata.id)
        guard Self.isSafeFilename(metadata.filename), metadata.byteCount >= 0,
              metadata.byteCount <= maximumByteCount else {
            throw AttachmentStoreError.corrupt(metadata.id)
        }
        guard let root = try openCASRoot(id: metadata.id) else { throw AttachmentStoreError.missing(metadata.id) }
        defer { close(root) }
        guard let directory = try openCASDirectory(root, name: String(metadata.id.prefix(2)), id: metadata.id) else {
            throw AttachmentStoreError.missing(metadata.id)
        }
        defer { close(directory) }
        let descriptor = openat(directory, metadata.id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw AttachmentStoreError.missing(metadata.id) }
            throw casFileSystemError(errno, id: metadata.id)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw casFileSystemError(errno, id: metadata.id) }
        guard (info.st_mode & S_IFMT) == S_IFREG,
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
        let metadata = try Self.publicationMetadata(for: prepared, createdAt: createdAt,
            verifiedImageMIMEType: verifiedImageMIMEType)
        try Task.checkCancellation()
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let root = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: prepared.digest, operation: LOCK_SH)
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
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size == prepared.bytes.count else { throw AttachmentStoreError.corrupt(prepared.digest) }
            let bytes = try handle.read(upToCount: prepared.bytes.count + 1) ?? Data()
            guard bytes == prepared.bytes else { throw AttachmentStoreError.corrupt(prepared.digest) }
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
            try injectFault(.afterTemporaryFileCreation)
            try handle.write(contentsOf: prepared.bytes)
            try handle.synchronize()
            try Task.checkCancellation()
            try injectFault(.beforeTemporaryInstall)
            // linkat is exclusive, unlike rename which could replace a winner.
            if linkat(root, name, directory, prepared.digest, 0) != 0 {
                guard errno == EEXIST else { throw AttachmentStoreError.corrupt("cannot-install-blob") }
                try verifyExisting()
            }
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
        return .init(id: prepared.digest, filename: prepared.filename, mimeType: mime,
            byteCount: Int64(prepared.bytes.count), kind: Self.kind(for: mime), createdAt: createdAt)
    }

    public func remove(id: String) throws {
        try deletion(id: id, quarantined: false)()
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
        try moveCASFile(id: id, intoQuarantine: true)
    }

    /// Idempotently restores a quarantined blob when a reference reappears.
    public func restore(id: String) throws {
        try moveCASFile(id: id, intoQuarantine: false)
    }

    /// A verified destination can retire a duplicate. An invalid destination
    /// must leave the source intact so the pending transition can be repaired.
    private func moveCASFile(id: String, intoQuarantine: Bool) throws {
        try validateIdentifier(id)
        guard let root = try openCASRoot(id: id) else { throw AttachmentStoreError.missing(id) }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: id, operation: LOCK_EX)
        func shardDescriptor(quarantined: Bool, create: Bool) throws -> Int32? {
            if !quarantined { return try openCASDirectory(root, name: String(id.prefix(2)), id: id, create: create) }
            guard let quarantine = try openCASDirectory(root, name: "quarantine", id: id, create: create) else { return nil }
            defer { Darwin.close(quarantine) }
            return try openCASDirectory(quarantine, name: String(id.prefix(2)), id: id, create: create)
        }
        let source = try shardDescriptor(quarantined: !intoQuarantine, create: false)
        defer { if let source { Darwin.close(source) } }
        var destination = try shardDescriptor(quarantined: intoQuarantine, create: false)
        defer { if let destination { Darwin.close(destination) } }
        func discardSource() throws {
            guard let source, try containsCASFile(source, id: id) else { return }
            try injectFault(.afterDuplicateValidation)
            guard unlinkat(source, id, 0) == 0 || errno == ENOENT else { throw casFileSystemError(errno, id: id) }
        }
        if let destination, try validateCASFile(destination, id: id) {
            try discardSource()
            return
        }
        guard let sourceDirectory = source, try validateCASFile(sourceDirectory, id: id) else { throw AttachmentStoreError.missing(id) }
        if destination == nil { destination = try shardDescriptor(quarantined: intoQuarantine, create: true) }
        guard let target = destination else { throw AttachmentStoreError.corrupt(id) }
        if renameatx_np(sourceDirectory, id, target, id, UInt32(RENAME_EXCL)) != 0 {
            let failure = errno
            guard failure == EEXIST || failure == ENOENT else { throw casFileSystemError(failure, id: id) }
            // Another transfer or ingest may have installed the destination.
            // Validate that winner before discarding any surviving source.
            guard try validateCASFile(target, id: id) else { throw AttachmentStoreError.missing(id) }
            try discardSource()
        }
    }

    public func deleteQuarantined(id: String) throws {
        try quarantineDeletion(id: id)()
    }

    /// Synchronous capabilities let the SQLite authority hold its write
    /// transaction across validation and unlink without an actor suspension.
    nonisolated func quarantineDeletion(id: String) -> @Sendable () throws -> Void {
        deletion(id: id, quarantined: true)
    }

    /// A stale inventory cannot prove absence when retiring an index row.
    /// This capability checks both namespaces under the same root lock while
    /// the repository holds its writer transaction; access failures propagate.
    nonisolated func absenceCheck(id: String) -> @Sendable () throws -> Bool {
        {
            try self.validateIdentifier(id)
            guard let root = try self.openCASRoot(id: id) else { return true }
            defer { Darwin.close(root) }
            try self.coordinateCASRoot(root, id: id, operation: LOCK_SH)
            let name = String(id.prefix(2))
            if let shard = try self.openCASDirectory(root, name: name, id: id) {
                defer { Darwin.close(shard) }
                if try self.containsCASFile(shard, id: id) { return false }
            }
            if let quarantine = try self.openCASDirectory(root, name: "quarantine", id: id) {
                defer { Darwin.close(quarantine) }
                if let shard = try self.openCASDirectory(quarantine, name: name, id: id) {
                    defer { Darwin.close(shard) }
                    if try self.containsCASFile(shard, id: id) { return false }
                }
            }
            return true
        }
    }

    private nonisolated func deletion(id: String, quarantined: Bool) -> @Sendable () throws -> Void {
        {
            try self.validateIdentifier(id)
            guard let root = try self.openCASRoot(id: id) else { return }
            defer { Darwin.close(root) }
            try self.coordinateCASRoot(root, id: id, operation: LOCK_EX)
            let parent: Int32
            if quarantined {
                guard let quarantine = try self.openCASDirectory(root, name: "quarantine", id: id) else { return }
                parent = quarantine
            } else { parent = root }
            defer { if quarantined { Darwin.close(parent) } }
            guard let shard = try self.openCASDirectory(parent, name: String(id.prefix(2)), id: id) else { return }
            defer { Darwin.close(shard) }
            guard try self.containsCASFile(shard, id: id) else { return }
            guard unlinkat(shard, id, 0) == 0 || errno == ENOENT else { throw self.casFileSystemError(errno, id: id) }
        }
    }

    nonisolated func byteValidation(for metadata: AttachmentMetadata) -> @Sendable () throws -> Void {
        {
            try self.validateIdentifier(metadata.id)
            guard metadata.byteCount >= 0,
                  metadata.byteCount <= AttachmentLimits.byteLimit(filename: metadata.filename, mimeType: metadata.mimeType) else {
                throw AttachmentStoreError.corrupt(metadata.id)
            }
            guard let root = try self.openCASRoot(id: metadata.id) else { throw AttachmentStoreError.missing(metadata.id) }
            defer { Darwin.close(root) }
            try self.coordinateCASRoot(root, id: metadata.id, operation: LOCK_SH)
            let name = String(metadata.id.prefix(2))
            if let shard = try self.openCASDirectory(root, name: name, id: metadata.id) {
                defer { Darwin.close(shard) }
                if try self.validateCASFile(shard, metadata: metadata) { return }
            }
            if let quarantine = try self.openCASDirectory(root, name: "quarantine", id: metadata.id) {
                defer { Darwin.close(quarantine) }
                if let shard = try self.openCASDirectory(quarantine, name: name, id: metadata.id) {
                    defer { Darwin.close(shard) }
                    if try self.validateCASFile(shard, metadata: metadata) { return }
                }
            }
            throw AttachmentStoreError.missing(metadata.id)
        }
    }

    private nonisolated func coordinateCASRoot(_ root: Int32, id: String, operation: Int32) throws {
        try injectFault(.beforeFileCoordination)
        // Callers close the locked descriptor before returning to Lifecycle's
        // next SQL operation; no actor suspension occurs while it is held.
        while flock(root, operation) != 0 {
            guard errno == EINTR else { throw casFileSystemError(errno, id: id) }
        }
    }

    private nonisolated func openCASRoot(id: String) throws -> Int32? {
        let descriptor = Darwin.open(rootURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor >= 0 { return descriptor }
        if errno == ENOENT { return nil }
        throw casFileSystemError(errno, id: id)
    }

    private nonisolated func openCASDirectory(_ parent: Int32, name: String, id: String, create: Bool = false) throws -> Int32? {
        if create {
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw casFileSystemError(errno, id: id) }
        }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if descriptor >= 0 { return descriptor }
        if errno == ENOENT { return nil }
        throw casFileSystemError(errno, id: id)
    }

    private nonisolated func containsCASFile(_ directory: Int32, id: String) throws -> Bool {
        var info = stat()
        if fstatat(directory, id, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw casFileSystemError(errno, id: id)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw AttachmentStoreError.corrupt(id) }
        return true
    }

    private nonisolated func casFileSystemError(_ code: Int32, id: String) -> any Error {
        // A substituted symlink or non-directory still violates the CAS
        // layout. Access, protection, I/O and resource failures do not prove
        // damaged bytes; retain their system code so callers can diagnose
        // the failure and retry after the filesystem becomes available.
        if code == ELOOP || code == ENOTDIR { return AttachmentStoreError.corrupt(id) }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// Admission checks the bytes on the opened inode, rather than trusting
    /// the digest-shaped filename or reopening a pathname after inspection.
    private nonisolated func validateCASFile(_ directory: Int32, metadata: AttachmentMetadata) throws -> Bool {
        try validateCASFile(directory, id: metadata.id, expectedByteCount: metadata.byteCount)
    }

    private nonisolated func validateCASFile(_ directory: Int32, id: String, expectedByteCount: Int64? = nil) throws -> Bool {
        let descriptor = openat(directory, id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return false }
            throw casFileSystemError(errno, id: id)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw casFileSystemError(errno, id: id) }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= AttachmentLimits.videoBytes else { throw AttachmentStoreError.corrupt(id) }
        if let expectedByteCount, info.st_size != expectedByteCount { throw AttachmentStoreError.corrupt(id) }
        let fileByteCount = Int64(info.st_size)
        var hasher = SHA256(), byteCount: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: min(256 * 1_024, Int(fileByteCount - byteCount) + 1)) ?? Data()
            if chunk.isEmpty { break }
            byteCount += Int64(chunk.count)
            guard byteCount <= fileByteCount else { throw AttachmentStoreError.corrupt(id) }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard byteCount == fileByteCount, digest == id else { throw AttachmentStoreError.corrupt(id) }
        return true
    }

    public func inventory() throws -> AttachmentStoreInventory {
        var active: [String: Int64] = [:]
        var quarantined: [String: Int64] = [:]
        var temporary: [URL] = []
        var rootInfo = stat()
        if lstat(rootURL.path, &rootInfo) != 0 {
            if errno == ENOENT { return .init(active: active, quarantined: quarantined, temporaryFiles: temporary) }
            throw casFileSystemError(errno, id: "unsafe-root-directory")
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw AttachmentStoreError.corrupt("unsafe-root-directory")
        }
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

    @discardableResult
    public func removeTemporaryFile(_ url: URL) throws -> Bool {
        let name = url.lastPathComponent
        guard url.isFileURL,
              url.standardizedFileURL.deletingLastPathComponent().path == rootURL.standardizedFileURL.path,
              name.hasPrefix(".ingest-") else {
            throw AttachmentStoreError.corrupt("unsafe-temporary-path")
        }
        try injectFault(.beforeTemporaryFileOpen)
        guard let root = try openCASRoot(id: "unsafe-temporary-path") else { return false }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: "unsafe-temporary-path", operation: LOCK_EX)
        var info = stat()
        if fstatat(root, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw casFileSystemError(errno, id: "unsafe-temporary-path")
        }
        // Temporary files are direct leaves. Never recurse into a directory,
        // or reopen the root pathname after pinning its descriptor.
        guard (info.st_mode & S_IFMT) != S_IFDIR else {
            throw AttachmentStoreError.corrupt("unsafe-temporary-path")
        }
        try injectFault(.beforeTemporaryFileUnlink)
        if unlinkat(root, name, 0) == 0 { return true }
        if errno == ENOENT { return false }
        throw casFileSystemError(errno, id: "unsafe-temporary-path")
    }

    private nonisolated func blobURL(id: String) -> URL {
        rootURL.appending(path: String(id.prefix(2)), directoryHint: .isDirectory).appending(path: id)
    }

    private nonisolated func quarantineURL(id: String) -> URL {
        rootURL.appending(path: "quarantine", directoryHint: .isDirectory)
            .appending(path: String(id.prefix(2)), directoryHint: .isDirectory)
            .appending(path: id)
    }

    private func isSafeRegularFile(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw casFileSystemError(errno, id: url.lastPathComponent)
        }
        guard (info.st_mode & S_IFMT) != S_IFLNK else { throw AttachmentStoreError.corrupt(url.lastPathComponent) }
        return (info.st_mode & S_IFMT) == S_IFREG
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

    private nonisolated func validateIdentifier(_ id: String) throws {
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
