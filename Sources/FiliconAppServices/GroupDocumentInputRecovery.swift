import Foundation
import Darwin
import FiliconAgents
import FiliconPersistence
import FiliconDomain

/// A stable cross-process fence for pending group-document input and recovery.
/// Never unlink the lock file: all participating hosts must lock the same inode.
public final class GroupDocumentInputFence: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    public static func acquire(root: URL) throws -> GroupDocumentInputFence {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw GroupDocumentError.unavailable }
        defer { Darwin.close(directory) }
        let fd = openat(directory, ".group-document-input.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw GroupDocumentError.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd); throw GroupDocumentError.unavailable
        }
        return .init(descriptor: fd)
    }

    public var isActive: Bool { lock.withLock { descriptor >= 0 } }
    public func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1
        }
    }
    deinit { close() }
}

public enum GroupDocumentInputRecovery {
    /// Call while holding the original fence. A mismatch or unreadable group
    /// envelope leaves both the journal and the references untouched.
    public static func recover(fence: GroupDocumentInputFence, lifecycle: AttachmentLifecycle,
                               groups: GroupService) async throws {
        guard fence.isActive else { throw CancellationError() }
        for input in try await lifecycle.pendingGroupDocumentInputs() {
            guard fence.isActive else { throw CancellationError() }
            let saved = try await groups.durableDocumentInput(owner: input.owner, blobIDs: input.blobIDs)
            guard fence.isActive else { throw CancellationError() }
            if let saved {
                // Restore an indexed reference if interruption left only its
                // staged blob; never finalize a saved row with missing bytes.
                for document in saved {
                    guard fence.isActive else { throw CancellationError() }
                    try await lifecycle.addReference(document, owner: input.owner)
                }
            } else {
                for blobID in input.blobIDs {
                    guard fence.isActive else { throw CancellationError() }
                    try await lifecycle.removeReference(blobID: blobID, owner: input.owner)
                }
            }
            guard fence.isActive else { throw CancellationError() }
            try await lifecycle.finishGroupDocumentInput(input)
        }
    }
}

public enum DirectThreadDraftError: LocalizedError {
    case unavailable
    public var errorDescription: String? { "Thread attachments are temporarily unavailable. Try again." }
}

/// Serializes direct-thread draft attachment sends and recovery across hosts.
/// The lock file is never removed so every host observes the same inode.
public final class DirectThreadDraftInputFence: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    private init(descriptor: Int32) { self.descriptor = descriptor }

    public static func acquire(root: URL) throws -> DirectThreadDraftInputFence {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw DirectThreadDraftError.unavailable }
        defer { Darwin.close(directory) }
        let fd = openat(directory, ".direct-thread-draft-input.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw DirectThreadDraftError.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd); throw DirectThreadDraftError.unavailable
        }
        return .init(descriptor: fd)
    }

    public var isActive: Bool { lock.withLock { descriptor >= 0 } }
    public func close() {
        lock.withLock {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1
        }
    }
    deinit { close() }
}

public enum DirectThreadDraftInputRecovery {
    private struct Key: Hashable {
        let scope: DirectThreadDraftAttachmentScope
        let messageID: UUID
    }

    /// A saved exact input consumes its pinned uploads; a provably unposted
    /// input becomes a draft again. Ambiguous or unreadable evidence is left
    /// untouched for a later recovery attempt.
    public static func recover(fence: DirectThreadDraftInputFence, lifecycle: AttachmentLifecycle,
                               conversations: ConversationStore, scope: DirectThreadDraftAttachmentScope? = nil) async throws {
        guard fence.isActive else { throw CancellationError() }
        let pending = try await lifecycle.pendingDirectThreadDraftUploads()
        var groups: [Key: [DirectThreadDraftAttachment]] = [:]
        for record in pending where scope == nil || record.scope == scope {
            guard let messageID = record.pendingMessageID else { throw DirectThreadDraftError.unavailable }
            groups[Key(scope: record.scope, messageID: messageID), default: []].append(record)
        }
        for (key, records) in groups {
            guard fence.isActive else { throw CancellationError() }
            guard let chat = try await conversations.conversation(id: key.scope.conversationID) else {
                for record in records { try await lifecycle.abort(record.upload) }
                continue
            }
            guard fence.isActive else { throw CancellationError() }
            guard chat.agentBinding == nil || chat.agentBinding?.accountID == key.scope.accountID else {
                if scope != nil { throw DirectThreadDraftError.unavailable }
                continue
            }
            let matching = chat.messages.filter { $0.id == key.messageID }
            guard matching.count <= 1 else { throw DirectThreadDraftError.unavailable }
            if let message = matching.first {
                guard message.role == .user, message.branched, message.replyToMessageID == key.scope.rootID,
                      records.allSatisfy({ record in message.attachments.contains { matches($0, record.upload.metadata) } }) else {
                    throw DirectThreadDraftError.unavailable
                }
                for record in records {
                    guard fence.isActive else { throw CancellationError() }
                    _ = try await lifecycle.commit(record.upload, to: .init(conversationID: key.scope.conversationID, messageID: key.messageID))
                }
            } else {
                let roots = chat.messages.filter { $0.id == key.scope.rootID }
                if roots.isEmpty {
                    for record in records { try await lifecycle.abort(record.upload) }
                    continue
                }
                guard roots.count == 1, let root = roots.first, !root.branched,
                      (root.role == .user || root.role == .assistant),
                      !root.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !root.attachments.isEmpty || root.remoteAttachment != nil || root.remoteImages != nil else { throw DirectThreadDraftError.unavailable }
                guard fence.isActive else { throw CancellationError() }
                try await lifecycle.resetDirectThreadDraftSend(scope: key.scope, uploads: records.map(\.upload), messageID: key.messageID)
            }
        }
        let ready = try await lifecycle.allDirectThreadDraftUploads().filter { $0.pendingMessageID == nil && (scope == nil || $0.scope == scope) }
        for (draftScope, records) in Dictionary(grouping: ready, by: \.scope) {
            guard fence.isActive else { throw CancellationError() }
            let chat = try await conversations.conversation(id: draftScope.conversationID)
            if chat == nil || chat?.messages.contains(where: { $0.id == draftScope.rootID }) == false {
                for record in records { try await lifecycle.abort(record.upload) }
            }
        }
    }

    private static func matches(_ saved: AttachmentMetadata, _ upload: AttachmentMetadata) -> Bool {
        saved.id == upload.id && saved.filename == upload.filename && saved.mimeType == upload.mimeType
            && saved.byteCount == upload.byteCount && saved.kind == upload.kind
            && abs(saved.createdAt.timeIntervalSince(upload.createdAt)) < 0.001 && saved.altText == nil
    }
}
