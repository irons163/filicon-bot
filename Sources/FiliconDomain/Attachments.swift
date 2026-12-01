import Foundation
import Darwin

public enum AttachmentKind: String, Codable, Hashable, Sendable {
    case image
    case video
    case audio
    case document
    case other

    public var inputModality: AIModelModality? {
        switch self {
        case .image: .image
        case .video: .video
        case .audio: .audio
        case .document: .document
        case .other: nil
        }
    }

    public func isSupported(by capabilities: AIModelCapabilities?) -> Bool {
        guard let capabilities else { return true }
        return inputModality.map(capabilities.inputModalities.contains) ?? false
    }
}

/// Formats this adapter can encode, independently of the model catalog.
public struct ProviderAttachmentInput: Hashable, Sendable {
    public let kinds: Set<AttachmentKind>
    public let documentMIMETypes: Set<String>?
    public let pdfRequiresImageInput: Bool
    public let maximumDocumentBytesPerRequest: Int64?

    public init(kinds: Set<AttachmentKind>, documentMIMETypes: Set<String>? = nil,
                pdfRequiresImageInput: Bool = false, maximumDocumentBytesPerRequest: Int64? = nil) {
        self.kinds = kinds
        self.documentMIMETypes = documentMIMETypes
        self.pdfRequiresImageInput = pdfRequiresImageInput
        self.maximumDocumentBytesPerRequest = maximumDocumentBytesPerRequest
    }

    public func accepts(_ attachment: AttachmentMetadata, model capabilities: AIModelCapabilities? = nil) -> Bool {
        guard kinds.contains(attachment.kind), attachment.kind.isSupported(by: capabilities) else { return false }
        if attachment.kind == .document {
            if let documentMIMETypes, !documentMIMETypes.contains(attachment.mimeType) { return false }
            if pdfRequiresImageInput, attachment.mimeType.lowercased() == "application/pdf", let capabilities {
                return capabilities.inputModalities.contains(.image)
            }
        }
        return true
    }

    public func remainingDocumentBytes(_ remaining: Int64, for kind: AttachmentKind, byteCount: Int64) -> Int64? {
        guard kind == .document else { return remaining }
        guard let limit = maximumDocumentBytesPerRequest, byteCount > 0, byteCount < limit, byteCount <= remaining
        else { return nil }
        return remaining - byteCount
    }

    public func exceedsDocumentBudget(_ attachments: [AttachmentMetadata]) -> Bool {
        guard var remaining = maximumDocumentBytesPerRequest else { return false }
        for attachment in attachments {
            guard let next = remainingDocumentBytes(remaining, for: attachment.kind, byteCount: attachment.byteCount)
            else { return true }
            remaining = next
        }
        return false
    }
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

/// The account and conversation that own a staged composer attachment.
public struct AttachmentDraftOwner: Codable, Hashable, Sendable {
    public let accountID: String
    public let conversationID: UUID

    public init(accountID: String, conversationID: UUID) {
        self.accountID = accountID
        self.conversationID = conversationID
    }

    public var isValid: Bool {
        !accountID.isEmpty && accountID.utf8.count <= 1_024
            && !accountID.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

public struct AttachmentDraftUpload: Equatable, Sendable {
    public let upload: StagedAttachment
    public let owner: AttachmentDraftOwner
    public let sendingMessageID: UUID?
    public let sendingProcessID: Int32?
    public let sendingProcessStartSeconds: Int64?
    public let sendingProcessStartMicroseconds: Int64?

    public init(upload: StagedAttachment, owner: AttachmentDraftOwner, sendingMessageID: UUID? = nil,
                sendingProcessID: Int32? = nil, sendingProcessStartSeconds: Int64? = nil,
                sendingProcessStartMicroseconds: Int64? = nil) {
        self.upload = upload
        self.owner = owner
        self.sendingMessageID = sendingMessageID
        self.sendingProcessID = sendingProcessID
        self.sendingProcessStartSeconds = sendingProcessStartSeconds
        self.sendingProcessStartMicroseconds = sendingProcessStartMicroseconds
    }
}

/// A PID can be reused, so a durable send also records the process start time.
public struct AttachmentSendProcessIdentity: Equatable, Sendable {
    public let pid: Int32
    public let startSeconds: Int64
    public let startMicroseconds: Int64

    public init(pid: Int32, startSeconds: Int64, startMicroseconds: Int64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    public static func capture(pid: Int32) -> Self? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return nil }
        let seconds = Int64(info.kp_proc.p_starttime.tv_sec)
        let microseconds = Int64(info.kp_proc.p_starttime.tv_usec)
        guard seconds > 0, (0..<1_000_000).contains(microseconds) else { return nil }
        return .init(pid: pid, startSeconds: seconds, startMicroseconds: microseconds)
    }

    public var isAliveOrIndeterminate: Bool {
        if kill(pid, 0) != 0 { return errno != ESRCH }
        guard let current = Self.capture(pid: pid) else { return true }
        return current == self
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
