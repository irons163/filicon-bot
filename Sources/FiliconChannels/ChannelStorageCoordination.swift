import Darwin
import Foundation

/// A kernel-held owner marker; another instance can distinguish a live worker
/// from one whose process has exited without trusting a reusable PID.
final class ChannelProcessLease: @unchecked Sendable {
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
        guard let dir = try Self.openDirectory(directory, create: true) else { throw ChannelServiceError.concurrentUpdate }
        defer { close(dir) }
        let fd = openat(dir, "\(id.uuidString).lock", O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw ChannelServiceError.concurrentUpdate }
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
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { throw ChannelServiceError.concurrentUpdate }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { _ = flock(fd, LOCK_UN); return false }
        guard errno == EWOULDBLOCK || errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return true
    }
}

enum ChannelStoreLock {
    static func withLock<Value>(_ store: URL, _ operation: () throws -> Value) throws -> Value {
        let parent = store.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        var fd: Int32 = -1
        while fd < 0 {
            fd = openat(directory, ".\(store.lastPathComponent).lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if fd >= 0 { break }
            let code = errno
            guard code == ENOENT || code == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            usleep(1_000)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { throw ChannelServiceError.concurrentUpdate }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw ChannelServiceError.concurrentUpdate }
            usleep(10_000)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }

    static func read(_ store: URL) throws -> Data? {
        var info = stat()
        if lstat(store.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ChannelServiceError.invalidEnvelope }
        return try Data(contentsOf: store)
    }
}
