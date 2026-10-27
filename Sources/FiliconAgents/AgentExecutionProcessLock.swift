import Darwin
import Foundation

/// Advisory per-agent lock for hosts using the same local data root. Lock files
/// are stable and must not be removed while any host is running; unlinking one
/// would let a second host lock a different inode for the same agent.
enum AgentExecutionProcessLock {
    static func run<Value: Sendable>(directory: URL?, agentID: UUID,
                                    operation: @Sendable () async throws -> Value) async throws -> Value {
        guard let directory else { return try await operation() }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(parent) }
        let filename = agentID.uuidString.lowercased() + ".lock"
        let fd = openat(parent, filename, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw POSIXError(.EINVAL)
        }
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EAGAIN || failure == EINTR else {
                throw POSIXError(.init(rawValue: failure) ?? .EIO)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        defer { flock(fd, LOCK_UN) }
        try Task.checkCancellation()
        return try await operation()
    }
}
