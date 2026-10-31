import Foundation
import Darwin
import FiliconAgents
import FiliconPersistence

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
