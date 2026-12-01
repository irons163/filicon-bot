import Foundation
import ImageIO
import Darwin
import FiliconDomain

public enum AgentImageError: String, LocalizedError, Sendable {
    case invalid = "Choose a valid, single-frame PNG, JPEG, GIF or WebP image."
    case limit = "Use at most 4 images, 5 MB each and 12 MB total."
    case galleryLimit = "Use images up to 5 MB each and 12 MB total."
    case galleryInvalid = "Choose a valid PNG, JPEG, GIF, WebP, TIFF, BMP, AVIF, ICO, HEIC, HEIF or supported self-contained SVG image within the decoding limits."
    case unavailable = "This image is not available in the current request."
    case unsupported = "The recipient model does not support image input. No image was sent to the model."
    case group = "Forwarding images to a group with SendToAgent is not supported."
    public var errorDescription: String? { rawValue }
}

public enum AgentImageDraftError: LocalizedError, Sendable, Equatable {
    case unavailable, capacity
    public var errorDescription: String? {
        switch self {
        case .unavailable: "These draft images are no longer available. Select them again."
        case .capacity: "Too many draft images are open. Remove some and try again."
        }
    }
}

/// An in-memory human selection. No content-addressed file is installed until
/// the host has admitted the send; removing it cannot affect saved messages.
public struct AgentImageDraftSelection: Sendable, Equatable {
    public let id: UUID
    public let images: [AttachmentMetadata]
}

/// Kept by the owning composer; abandoning it schedules release of its drafts.
public final class AgentImageDraftOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var cleanup: [UUID: @Sendable () -> Void] = [:]
    public init() {}
    fileprivate func register(_ id: UUID, cleanup action: @escaping @Sendable () -> Void) {
        lock.withLock { cleanup[id] = action }
    }
    fileprivate func unregister(_ id: UUID) { lock.withLock { _ = cleanup.removeValue(forKey: id) } }
    deinit { for action in lock.withLock({ Array(cleanup.values) }) { action() } }
}

public actor AgentImageDraftStore {
    private struct Draft {
        let accountID: String
        let generation: UInt64
        let images: [InferenceAttachment]
        weak var owner: AgentImageDraftOwner?
    }
    private let maximumBytes: Int
    private var drafts: [UUID: Draft] = [:]
    private var usedBytes = 0

    public init(maximumBytes: Int = 96 * 1_024 * 1_024) { self.maximumBytes = max(0, maximumBytes) }

    public func create(_ files: [PreparedAgentPublicationFile], owner: AgentImageDraftOwner, accountID: String,
                       generation: UInt64) throws -> AgentImageDraftSelection {
        try Task.checkCancellation()
        for (id, draft) in drafts where draft.owner == nil { discard(id) }
        guard !accountID.isEmpty, !files.isEmpty, files.count <= 4,
              Set(files.map(\.digest)).count == files.count else { throw AgentImageError.limit }
        var total = 0, images: [InferenceAttachment] = []
        for file in files {
            let mime = try AgentImageStore.validate(file.bytes)
            let filename = file.filename.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !filename.isEmpty, filename != ".", filename != ".." else { throw AttachmentStoreError.invalidFilename }
            total += file.bytes.count
            guard total <= AgentImageStore.maximumGalleryBytes else { throw AgentImageError.limit }
            let metadata = AttachmentMetadata(id: file.digest, filename: filename, mimeType: mime,
                byteCount: Int64(file.bytes.count), kind: .image)
            images.append(.init(metadata: metadata, data: file.bytes))
        }
        guard total <= maximumBytes - usedBytes else { throw AgentImageDraftError.capacity }
        let id = UUID()
        drafts[id] = .init(accountID: accountID, generation: generation, images: images, owner: owner)
        usedBytes += total
        owner.register(id) { [weak self] in Task { await self?.discard(id) } }
        return .init(id: id, images: images.map(\.metadata))
    }

    public func load(_ selection: UUID, matching images: [AttachmentMetadata], accountID: String,
                     generation: UInt64) throws -> [InferenceAttachment] {
        try Task.checkCancellation()
        guard let draft = drafts[selection], draft.owner != nil, draft.accountID == accountID, draft.generation == generation,
              draft.images.map(\.metadata) == images else { throw AgentImageDraftError.unavailable }
        return draft.images
    }

    /// Preview lookup supplies bytes only; it does not authorize a send.
    public func previewBytes(for image: AttachmentMetadata, accountID: String, generation: UInt64) -> Data? {
        guard image.kind == .image else { return nil }
        for draft in drafts.values where draft.owner != nil && draft.accountID == accountID && draft.generation == generation {
            if let found = draft.images.first(where: {
                $0.metadata.id == image.id && $0.metadata.mimeType == image.mimeType && $0.metadata.byteCount == image.byteCount
            }) { return found.data }
        }
        return nil
    }

    public func thumbnail(for image: AttachmentMetadata, accountID: String, generation: UInt64) throws -> Data? {
        guard let bytes = previewBytes(for: image, accountID: accountID, generation: generation) else { return nil }
        return try RemoteAttachmentImagePreparation.thumbnail(for: bytes, original: image).data
    }

    public func inlinePreview(for image: AttachmentMetadata, accountID: String,
                              generation: UInt64) throws -> RemoteAttachmentImagePreparation.InlinePreview? {
        guard let bytes = previewBytes(for: image, accountID: accountID, generation: generation) else { return nil }
        return try RemoteAttachmentImagePreparation.inlinePreview(for: bytes, original: image)
    }

    public func discard(_ id: UUID) {
        guard let removed = drafts.removeValue(forKey: id) else { return }
        removed.owner?.unregister(id)
        usedBytes -= removed.images.reduce(0) { $0 + $1.data.count }
    }

    public var byteCount: Int { usedBytes }

    public func discardAll() { for id in Array(drafts.keys) { discard(id) } }
}

/// Separate, immutable mailbox blobs. No arbitrary model URL/path reads; the
/// host imports files explicitly selected by the user and tools pass IDs only.
public actor AgentImageStore {
    public static let maximumBytes = 5 * 1_024 * 1_024
    public static let maximumGalleryBytes = 12 * 1_024 * 1_024
    private let store: AttachmentStore
    public init(rootURL: URL) { store = AttachmentStore(rootURL: rootURL) }

    public func importImage(fileURL: URL) async throws -> AttachmentMetadata {
        let prepared = try await prepareUserSelectedImage(fileURL: fileURL)
        return try await importImage(data: prepared.bytes, filename: prepared.filename)
    }

    /// Capture the selected file once so the caller can reserve quota for the
    /// exact content that will be installed, without reopening a mutable URL.
    public func prepareUserSelectedImage(fileURL: URL) async throws -> PreparedAgentPublicationFile {
        guard fileURL.isFileURL else { throw AgentImageError.invalid }
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw AgentImageError.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw AgentImageError.invalid }
        guard info.st_size > 0, info.st_size <= Self.maximumBytes else { throw AgentImageError.limit }
        let bytes = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        try Task.checkCancellation()
        _ = try Self.validate(bytes)
        return try PreparedAgentPublicationFile(bytes: bytes, filename: fileURL.lastPathComponent)
    }

    public func importImage(data: Data, filename: String) async throws -> AttachmentMetadata {
        let mime = try Self.validate(data)
        try Task.checkCancellation()
        return try await store.ingest(data: data, filename: filename, declaredMIMEType: mime)
    }

    public func storageInventory() async throws -> AttachmentStoreInventory {
        try await store.inventory()
    }

    /// Installs a reviewed snapshot using descriptor-relative, exclusive CAS
    /// creation. A shard/blob symlink or a corrupt existing blob cannot be reused.
    /// The host must reserve quota before calling this method.
    public func importCapturedGalleryImage(_ prepared: PreparedAgentGalleryImage,
        createdAt: Date = Date()) async throws -> AttachmentMetadata {
        guard try Self.validatePublishedImage(prepared.file.bytes) == prepared.mimeType else { throw AgentImageError.invalid }
        let installed = try await store.ingest(prepared: prepared.file, createdAt: createdAt,
            verifiedImageMIMEType: prepared.mimeType)
        // Image type comes from decoded bytes, not a potentially misleading
        // workspace filename. No unverified document is promoted to an image.
        return .init(id: installed.id, filename: installed.filename, mimeType: prepared.mimeType,
            byteCount: installed.byteCount, kind: .image, createdAt: installed.createdAt, altText: prepared.altText)
    }

    public func load(_ images: [AttachmentMetadata]) async throws -> [InferenceAttachment] {
        guard images.count <= 4 else { throw AgentImageError.limit }
        return try await loadVerifiedImages(images, limitError: .limit, allowsRepeatedSources: false)
    }

    /// Human-visible, host-reviewed publication only. Callers must validate the
    /// exact saved gallery layout and account scope. This is not a capability to
    /// pass more images into an inference request or a SendToAgent delivery.
    public func loadPublishedGallery(_ images: [AttachmentMetadata]) async throws -> [InferenceAttachment] {
        try await loadVerifiedImages(images, limitError: .galleryLimit, allowsRepeatedSources: true)
    }

    public nonisolated static func validatePublishedGalleryMetadata(_ images: [AttachmentMetadata]) throws {
        try validateMetadata(images, limitError: .galleryLimit, allowsRepeatedSources: true)
    }

    private nonisolated static func validateMetadata(_ images: [AttachmentMetadata], limitError: AgentImageError,
                                                    allowsRepeatedSources: Bool) throws {
        guard allowsRepeatedSources || Set(images.map(\.id)).count == images.count else { throw limitError }
        var remaining = Int64(Self.maximumGalleryBytes)
        var sources: [String: AttachmentMetadata] = [:]
        for image in images {
            guard image.byteCount > 0, image.byteCount <= Self.maximumBytes,
                  image.byteCount <= remaining else { throw limitError }
            remaining -= image.byteCount
            // Captions/names are occurrence-local; content size and decoded
            // MIME cannot disagree for the same content-addressed source.
            if let previous = sources[image.id],
               previous.byteCount != image.byteCount || previous.mimeType != image.mimeType {
                throw AgentImageError.invalid
            }
            sources[image.id] = image
        }
        guard images.allSatisfy({ $0.kind == .image }) else { throw AgentImageError.invalid }
    }

    private func loadVerifiedImages(_ images: [AttachmentMetadata], limitError: AgentImageError,
                                    allowsRepeatedSources: Bool) async throws -> [InferenceAttachment] {
        try Self.validateMetadata(images, limitError: limitError, allowsRepeatedSources: allowsRepeatedSources)
        var result: [InferenceAttachment] = []
        for image in images {
            try Task.checkCancellation()
            guard image.kind == .image else { throw AgentImageError.invalid }
            let bytes = try await store.data(for: image)
            let mime = try allowsRepeatedSources ? Self.validatePublishedImage(bytes) : Self.validate(bytes)
            guard mime == image.mimeType else { throw AgentImageError.invalid }
            result.append(.init(metadata: image, data: bytes))
        }
        try Task.checkCancellation()
        return result
    }

    /// Bounded display bytes, not a replacement for the original CAS image.
    /// Actor isolation keeps the potentially expensive decode off the UI actor.
    public func thumbnail(for image: AttachmentMetadata, maximumDimension: Int = 640) async throws -> Data {
        guard (1...1_024).contains(maximumDimension) else { throw AgentImageError.invalid }
        let original = try await loadPublishedGallery([image])
        guard let bytes = original.first?.data else { throw AgentImageError.galleryInvalid }
        return try RemoteAttachmentImagePreparation.thumbnail(for: bytes, original: image,
            maximumDimension: maximumDimension).data
    }

    public func inlinePreview(for image: AttachmentMetadata,
                              maximumDimension: Int = 640) async throws -> RemoteAttachmentImagePreparation.InlinePreview {
        let original = try await loadPublishedGallery([image])
        guard let bytes = original.first?.data else { throw AgentImageError.galleryInvalid }
        return try RemoteAttachmentImagePreparation.inlinePreview(for: bytes, original: image,
            maximumDimension: maximumDimension)
    }

    public nonisolated static func validatePublishedImage(_ data: Data) throws -> String {
        guard data.count <= maximumBytes else { throw AgentImageError.galleryLimit }
        do {
            return try RemoteAttachmentImagePreparation.metadata(for: data, filename: "gallery-image",
                createdAt: Date(timeIntervalSince1970: 0)).mimeType
        } catch is CancellationError { throw CancellationError() }
        catch { throw AgentImageError.galleryInvalid }
    }

    public static func validate(_ data: Data) throws -> String {
        guard !data.isEmpty, data.count <= maximumBytes else { throw AgentImageError.limit }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1,
              let type = CGImageSourceGetType(source) as String?,
              let mime = ["public.png": "image/png", "public.jpeg": "image/jpeg", "com.compuserve.gif": "image/gif", "org.webmproject.webp": "image/webp"][type],
              type != "com.compuserve.gif" || ExternalChannelImagePolicy.hasBoundedGIFLogicalScreen(data),
              type != "org.webmproject.webp" || ExternalChannelImagePolicy.hasBoundedStaticWebP(data),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= ExternalChannelImagePolicy.maximumImageDimension,
              height <= ExternalChannelImagePolicy.maximumImageDimension,
              width * height <= ExternalChannelImagePolicy.maximumImagePixels,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw AgentImageError.invalid }
        return mime
    }
}
