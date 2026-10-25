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
    case sourceChanged(filename: String)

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
        case .sourceChanged(let filename):
            "\(filename) changed while being attached. Try attaching it again."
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
    case beforeCASInstallation
    case beforeTemporaryCreation
    case beforeInventoryRootListing
    case beforeInventoryQuarantineListing
    case beforeInventoryShardListing
    case beforeInventoryEntryStat
    case afterCASInstallation
    case beforeTemporaryCleanup
    case beforeSourceFileOpen
    case afterSourceFileOpen
    case beforeSourceParentOpen
    case afterSourceParentOpen
    case afterSourceChunkCopy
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

        try injectFault(.beforeSourceParentOpen)
        // Preserve existing parent symlinks and search-only permissions, then
        // keep this resolved directory even if an ancestor pathname is rebound.
        let sourceParent = open(fileURL.deletingLastPathComponent().path, O_SEARCH | O_CLOEXEC)
        guard sourceParent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(sourceParent) }
        try injectFault(.afterSourceParentOpen)
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try validateRootDirectory()
        // Maintenance takes LOCK_EX. Keep this shared lock until the ingest
        // has installed its bytes and cleaned its temporary file, then close
        // it before Lifecycle starts the upload-index writer transaction.
        guard let root = try openCASRoot(id: "unsafe-root-directory") else { throw AttachmentStoreError.corrupt("unsafe-root-directory") }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: "unsafe-root-directory", operation: LOCK_SH)
        let temporaryName = ".ingest-\(UUID().uuidString)"
        let output = try createCASTemporary(root, name: temporaryName)
        defer {
            try? removeOwnCASTemporary(root, name: temporaryName, descriptor: output.fileDescriptor)
            try? output.close()
        }
        try injectFault(.beforeSourceFileOpen)
        // URL metadata is only a preflight. Validate the inode actually opened;
        // a replaced symlink must not redirect the read, and a FIFO must not wait.
        let source = openat(sourceParent, filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else {
            if errno == ELOOP { throw AttachmentStoreError.notRegularFile }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
        defer { try? input.close() }
        try injectFault(.afterSourceFileOpen)
        var sourceInfo = stat()
        guard fstat(source, &sourceInfo) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard (sourceInfo.st_mode & S_IFMT) == S_IFREG else { throw AttachmentStoreError.notRegularFile }
        guard sourceInfo.st_size <= limit else {
            throw AttachmentStoreError.tooLarge(filename: filename, limitBytes: limit)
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
            try injectFault(.afterSourceChunkCopy)
        }
        try output.synchronize()
        try injectFault(.beforeTemporaryInstall)

        var finalSourceInfo = stat()
        guard fstat(source, &finalSourceInfo) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Detect ordinary writes and truncation while copying, including when
        // the copied digest would otherwise reuse a valid existing CAS entry.
        // Names, link count and ctime may change without changing opened bytes.
        guard byteCount == sourceInfo.st_size,
              finalSourceInfo.st_size == sourceInfo.st_size,
              finalSourceInfo.st_mtimespec.tv_sec == sourceInfo.st_mtimespec.tv_sec,
              finalSourceInfo.st_mtimespec.tv_nsec == sourceInfo.st_mtimespec.tv_nsec else {
            throw AttachmentStoreError.sourceChanged(filename: filename)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard let directory = try openCASDirectory(root, name: String(digest.prefix(2)), id: digest, create: true) else {
            throw AttachmentStoreError.corrupt(digest)
        }
        defer { Darwin.close(directory) }
        if try !validateCASFile(directory, id: digest, expectedByteCount: byteCount) {
            try installCASFile(root: root, directory: directory, temporaryName: temporaryName,
                temporaryDescriptor: output.fileDescriptor, id: digest, byteCount: byteCount)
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
        guard let directory = try openCASDirectory(root, name: String(digest.prefix(2)), id: digest, create: true) else {
            throw AttachmentStoreError.corrupt(digest)
        }
        defer { Darwin.close(directory) }
        if try !validateCASFile(directory, id: digest, expectedByteCount: Int64(data.count)) {
            let temporaryName = ".ingest-data-\(UUID().uuidString)"
            let output = try createCASTemporary(root, name: temporaryName, protectUnlessOpen: true)
            defer {
                try? removeOwnCASTemporary(root, name: temporaryName, descriptor: output.fileDescriptor)
                try? output.close()
            }
            try injectFault(.afterTemporaryFileCreation)
            try output.write(contentsOf: data)
            try output.synchronize()
            try injectFault(.beforeTemporaryInstall)
            try installCASFile(root: root, directory: directory, temporaryName: temporaryName,
                temporaryDescriptor: output.fileDescriptor, id: digest, byteCount: Int64(data.count))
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
        guard let directory = try openCASDirectory(root, name: String(prepared.digest.prefix(2)), id: prepared.digest, create: true) else {
            throw AttachmentStoreError.corrupt(prepared.digest)
        }
        defer { Darwin.close(directory) }
        if try !validateCASFile(directory, id: prepared.digest, expectedByteCount: Int64(prepared.bytes.count)) {
            let name = ".ingest-publication-\(UUID().uuidString)"
            let handle = try createCASTemporary(root, name: name)
            defer {
                try? removeOwnCASTemporary(root, name: name, descriptor: handle.fileDescriptor)
                try? handle.close()
            }
            try injectFault(.afterTemporaryFileCreation)
            try handle.write(contentsOf: prepared.bytes)
            try handle.synchronize()
            try Task.checkCancellation()
            try injectFault(.beforeTemporaryInstall)
            try installCASFile(root: root, directory: directory, temporaryName: name,
                temporaryDescriptor: handle.fileDescriptor, id: prepared.digest, byteCount: Int64(prepared.bytes.count))
        }
        return metadata
    }

    /// Creation and writes stay relative to the already pinned CAS root.
    private nonisolated func createCASTemporary(_ root: Int32, name: String, protectUnlessOpen: Bool = false) throws -> FileHandle {
        try injectFault(.beforeTemporaryCreation)
        let descriptor = openat(root, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw casFileSystemError(errno, id: "unsafe-temporary-path") }
        if protectUnlessOpen {
            // Data Protection class B: NSFileProtectionCompleteUnlessOpen.
            let protectionClassB: Int32 = 2
            if fcntl(descriptor, F_SETPROTECTIONCLASS, protectionClassB) != 0 {
                let failure = errno
                try? removeOwnCASTemporary(root, name: name, descriptor: descriptor)
                Darwin.close(descriptor)
                throw casFileSystemError(failure, id: "unsafe-temporary-path")
            }
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Keep the writer open while proving the name still belongs to this ingest.
    /// A replacement is left for explicit maintenance, never unlinked by name alone.
    private nonisolated func removeOwnCASTemporary(_ root: Int32, name: String, descriptor: Int32) throws {
        try injectFault(.beforeTemporaryCleanup)
        var owned = stat(), current = stat()
        guard fstat(descriptor, &owned) == 0 else { throw casFileSystemError(errno, id: "unsafe-temporary-path") }
        guard fstatat(root, name, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw casFileSystemError(errno, id: "unsafe-temporary-path")
        }
        guard (owned.st_mode & S_IFMT) == S_IFREG,
              (current.st_mode & S_IFMT) == S_IFREG,
              owned.st_dev == current.st_dev, owned.st_ino == current.st_ino else { return }
        guard unlinkat(root, name, 0) == 0 || errno == ENOENT else {
            throw casFileSystemError(errno, id: "unsafe-temporary-path")
        }
    }

    /// Exclusive installation never overwrites another publisher's winner.
    /// A collision is reusable only after full validation on the pinned shard.
    private nonisolated func installCASFile(root: Int32, directory: Int32, temporaryName: String,
        temporaryDescriptor: Int32, id: String, byteCount: Int64) throws {
        try injectFault(.beforeCASInstallation)
        var writtenFile = stat()
        guard fstat(temporaryDescriptor, &writtenFile) == 0 else { throw casFileSystemError(errno, id: id) }
        guard (writtenFile.st_mode & S_IFMT) == S_IFREG, writtenFile.st_size == byteCount else {
            throw AttachmentStoreError.corrupt(id)
        }
        guard try validateCASFile(root, id: id, expectedByteCount: byteCount,
            name: temporaryName, matching: writtenFile) else { throw AttachmentStoreError.missing(id) }
        if linkat(root, temporaryName, directory, id, 0) != 0 {
            let failure = errno
            guard failure == EEXIST else { throw casFileSystemError(failure, id: id) }
            guard try validateCASFile(directory, id: id, expectedByteCount: byteCount) else {
                throw AttachmentStoreError.missing(id)
            }
        } else {
            try injectFault(.afterCASInstallation)
            // Do not return metadata for a rebound name or mutated inode.
            // Preserve an unproven destination rather than deleting a later
            // publisher's file while handling the verification failure.
            guard try validateCASFile(directory, id: id, expectedByteCount: byteCount,
                matching: writtenFile) else { throw AttachmentStoreError.missing(id) }
        }
        guard fsync(directory) == 0, fsync(root) == 0 else { throw casFileSystemError(errno, id: id) }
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

    private nonisolated func validateCASFile(_ directory: Int32, id: String, expectedByteCount: Int64? = nil,
        name: String? = nil, matching expectedFile: stat? = nil) throws -> Bool {
        let descriptor = openat(directory, name ?? id, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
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
        if let expectedFile, info.st_dev != expectedFile.st_dev || info.st_ino != expectedFile.st_ino {
            throw AttachmentStoreError.corrupt(id)
        }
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
        guard let root = try openCASRoot(id: "unsafe-root-directory") else {
            return .init(active: active, quarantined: quarantined, temporaryFiles: temporary)
        }
        defer { Darwin.close(root) }
        try coordinateCASRoot(root, id: "unsafe-root-directory", operation: LOCK_SH)
        try injectFault(.beforeInventoryRootListing)
        for name in try directoryNames(root, id: "unsafe-root-directory") {
            if name.hasPrefix(".ingest-") {
                temporary.append(rootURL.appending(path: name)); continue
            }
            if name == "quarantine" {
                guard let directory = try openCASDirectory(root, name: name, id: "unsafe-quarantine-directory") else { continue }
                defer { Darwin.close(directory) }
                try scanCASDirectory(directory, into: &quarantined)
            } else if name.count == 2 {
                guard let directory = try openCASDirectory(root, name: name, id: "unsafe-prefix-directory") else { continue }
                defer { Darwin.close(directory) }
                try scanPrefixDirectory(directory, prefix: name, into: &active)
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

    private func scanCASDirectory(_ directory: Int32, into result: inout [String: Int64]) throws {
        try injectFault(.beforeInventoryQuarantineListing)
        for prefix in try directoryNames(directory, id: "unsafe-quarantine-directory") where prefix.count == 2 {
            guard let shard = try openCASDirectory(directory, name: prefix, id: "unsafe-prefix-directory") else { continue }
            defer { Darwin.close(shard) }
            try scanPrefixDirectory(shard, prefix: prefix, into: &result)
        }
    }

    private func scanPrefixDirectory(_ directory: Int32, prefix: String, into result: inout [String: Int64]) throws {
        try injectFault(.beforeInventoryShardListing)
        for id in try directoryNames(directory, id: "unsafe-prefix-directory") {
            guard id.count == 64, id.hasPrefix(prefix),
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            try injectFault(.beforeInventoryEntryStat)
            var info = stat()
            if fstatat(directory, id, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw casFileSystemError(errno, id: id)
            }
            guard (info.st_mode & S_IFMT) != S_IFLNK else { throw AttachmentStoreError.corrupt(id) }
            guard (info.st_mode & S_IFMT) == S_IFREG else { continue }
            guard info.st_size >= 0 else { throw AttachmentStoreError.corrupt(id) }
            result[id] = Int64(info.st_size)
        }
    }

    /// Enumerate an independently opened description of the pinned directory,
    /// without reopening its pathname or sharing a directory stream offset.
    private func directoryNames(_ descriptor: Int32, id: String) throws -> [String] {
        let iterator = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard iterator >= 0 else { throw casFileSystemError(errno, id: id) }
        guard let directory = fdopendir(iterator) else {
            let failure = errno
            Darwin.close(iterator)
            throw casFileSystemError(failure, id: id)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw casFileSystemError(errno, id: id) }
                break
            }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }) else { throw AttachmentStoreError.corrupt(id) }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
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
