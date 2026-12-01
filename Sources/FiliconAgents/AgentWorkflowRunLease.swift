import Darwin
import Foundation

/// A kernel-held process lifetime, independent of PID reuse. A run is only
/// recovered when its owning descriptor has actually been released.
final class AgentWorkflowRunLease: @unchecked Sendable {
    let id = UUID()
    private let directory: URL
    private let descriptor: Int32

    private static func directory(for store: URL) -> URL {
        store.deletingLastPathComponent().appending(path: ".\(store.lastPathComponent).owners")
    }

    private static func openDirectory(_ url: URL, create: Bool) throws -> Int32? {
        if create { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT && !create { return nil }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return fd
    }

    init(store: URL) throws {
        directory = Self.directory(for: store)
        guard let dir = try Self.openDirectory(directory, create: true) else { throw AgentWorkflowError.concurrentUpdate }
        defer { close(dir) }
        let fd = openat(dir, "\(id.uuidString).lock", O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw AgentWorkflowError.concurrentUpdate }
        descriptor = fd
    }

    deinit {
        _ = flock(descriptor, LOCK_UN); _ = close(descriptor)
        _ = unlink(directory.appending(path: "\(id.uuidString).lock").path)
    }

    static func isLive(_ id: UUID, store: URL) throws -> Bool {
        guard let dir = try openDirectory(directory(for: store), create: false) else { return false }
        defer { close(dir) }
        let fd = openat(dir, "\(id.uuidString).lock", O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && errno == ENOENT { return false }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw AgentWorkflowError.persistenceUnsafe
        }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
        guard errno == EWOULDBLOCK || errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return true
    }
}
