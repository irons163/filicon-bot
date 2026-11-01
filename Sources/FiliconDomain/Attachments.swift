import Foundation

public enum AttachmentKind: String, Codable, Hashable, Sendable {
    case image
    case video
    case audio
    case document
    case other
}

public struct AttachmentMetadata: Identifiable, Codable, Hashable, Sendable {
    /// Lowercase SHA-256 of the stored bytes.
    public let id: String
    public let filename: String
    public let mimeType: String
    public let byteCount: Int64
    public let kind: AttachmentKind
    public let createdAt: Date
    /// Message-local description, not part of the content-addressed blob identity.
    public var altText: String?

    public init(
        id: String,
        filename: String,
        mimeType: String,
        byteCount: Int64,
        kind: AttachmentKind,
        createdAt: Date = Date(),
        altText: String? = nil
    ) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.kind = kind
        self.createdAt = createdAt
        self.altText = altText
    }

    public var hasValidAltText: Bool {
        guard let altText else { return true }
        return !altText.isEmpty && altText.count <= 500 && altText.utf8.count <= 2_000
            && !altText.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Publication may annotate a current image, but cannot alter any source metadata.
    public func isAnnotation(of source: Self) -> Bool {
        var copy = self
        copy.altText = source.altText
        return hasValidAltText && copy == source
    }
}

/// The durable owner of attachment bytes. A message is deliberately part of
/// the identity so deleting one message cannot release another message's use
/// of the same content-addressed blob.
public struct AttachmentReferenceOwner: Codable, Hashable, Sendable {
    public let conversationID: UUID
    public let messageID: UUID

    public init(conversationID: UUID, messageID: UUID) {
        self.conversationID = conversationID
        self.messageID = messageID
    }
}

/// An upload which has bytes on disk but is not visible to a transcript yet.
/// Commit or abort this token; tokens are intentionally opaque and restart-safe.
public struct StagedAttachment: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let metadata: AttachmentMetadata

    public init(id: UUID, metadata: AttachmentMetadata) {
        self.id = id
        self.metadata = metadata
    }
}

/// Identity of an unsent direct-thread attachment draft. The account is part
/// of the durable scope, so changing accounts never transfers a draft.
public struct DirectThreadDraftAttachmentScope: Codable, Hashable, Sendable {
    public let accountID: String
    public let conversationID: UUID
    public let rootID: UUID

    public init(accountID: String, conversationID: UUID, rootID: UUID) {
        self.accountID = accountID; self.conversationID = conversationID; self.rootID = rootID
    }
}

public struct DirectThreadDraftAttachment: Codable, Hashable, Sendable {
    public let scope: DirectThreadDraftAttachmentScope
    public let upload: StagedAttachment
    public let pendingMessageID: UUID?

    public init(scope: DirectThreadDraftAttachmentScope, upload: StagedAttachment, pendingMessageID: UUID? = nil) {
        self.scope = scope; self.upload = upload; self.pendingMessageID = pendingMessageID
    }
}

public struct AttachmentStorageUsage: Codable, Equatable, Sendable {
    public let activeBytes: Int64
    public let quarantinedBytes: Int64
    public let stagedBytes: Int64
    public let uniqueBlobCount: Int

    public init(activeBytes: Int64, quarantinedBytes: Int64, stagedBytes: Int64, uniqueBlobCount: Int) {
        self.activeBytes = activeBytes
        self.quarantinedBytes = quarantinedBytes
        self.stagedBytes = stagedBytes
        self.uniqueBlobCount = uniqueBlobCount
    }
}

public struct AttachmentReconciliationReport: Codable, Equatable, Sendable {
    public var removedTemporaryFiles: Int
    public var repairedTransitions: Int
    public var quarantinedUnindexedBlobs: Int
    public var removedMissingRecords: Int

    public init(removedTemporaryFiles: Int = 0, repairedTransitions: Int = 0, quarantinedUnindexedBlobs: Int = 0, removedMissingRecords: Int = 0) {
        self.removedTemporaryFiles = removedTemporaryFiles
        self.repairedTransitions = repairedTransitions
        self.quarantinedUnindexedBlobs = quarantinedUnindexedBlobs
        self.removedMissingRecords = removedMissingRecords
    }
}

public struct AttachmentGarbageCollectionReport: Codable, Equatable, Sendable {
    public let quarantined: Int
    public let restored: Int
    public let deleted: Int

    public init(quarantined: Int = 0, restored: Int = 0, deleted: Int = 0) {
        self.quarantined = quarantined
        self.restored = restored
        self.deleted = deleted
    }
}

public enum AttachmentLimits {
    public static let regularBytes: Int64 = 25 * 1_024 * 1_024
    public static let videoBytes: Int64 = 200 * 1_024 * 1_024

    private static let videoExtensions: Set<String> = [
        "avi", "m4v", "mkv", "mov", "mp4", "mpeg", "mpg", "webm",
    ]

    public static func isVideo(filename: String) -> Bool {
        videoExtensions.contains((filename as NSString).pathExtension.lowercased())
    }

    public static func byteLimit(filename: String, mimeType: String? = nil) -> Int64 {
        let declaredVideo = mimeType?.lowercased().hasPrefix("video/") == true
        return isVideo(filename: filename) || declaredVideo ? videoBytes : regularBytes
    }
}
