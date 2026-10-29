import Darwin
import Foundation

/// Advisory per-agent lock for hosts using the same local data root. Lock files
/// are stable and must not be removed while any host is running; unlinking one
/// would let a second host lock a different inode for the same agent.
enum AgentExecutionProcessLock {
    /// A shared advisory lock advertises a live priority submission. The OS
    /// releases it if its host exits, so abandoned requests cannot block work.
    final class PriorityLease: @unchecked Sendable {
        private let mutex = NSLock()
        private var fd: Int32
        init(fd: Int32) { self.fd = fd }
        func release() {
            mutex.lock(); defer { mutex.unlock() }
            guard fd >= 0 else { return }
            flock(fd, LOCK_UN)
            Darwin.close(fd)
            fd = -1
        }
        deinit { release() }
    }

    private static func openFile(directory: URL, agentID: UUID, suffix: String) throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parent = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(parent) }
        let fd = openat(parent, agentID.uuidString.lowercased() + suffix,
                        O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            Darwin.close(fd)
            throw POSIXError(.EINVAL)
        }
        return fd
    }

    static func advertisePriority(directory: URL?, agentID: UUID) async throws -> PriorityLease? {
        guard let directory else { return nil }
        try Task.checkCancellation()
        let fd = try openFile(directory: directory, agentID: agentID, suffix: ".priority")
        do {
            while true {
                try Task.checkCancellation()
                if flock(fd, LOCK_SH | LOCK_NB) == 0 { return PriorityLease(fd: fd) }
                let failure = errno
                guard failure == EWOULDBLOCK || failure == EAGAIN || failure == EINTR else {
                    throw POSIXError(.init(rawValue: failure) ?? .EIO)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch { Darwin.close(fd); throw error }
    }

    /// Only the holder of the execution lock probes this file. Its monitor
    /// must finish before that lock is released, so probes cannot overlap.
    private static func hasPriorityWaiter(fd: Int32) throws -> Bool? {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        let failure = errno
        if failure == EWOULDBLOCK || failure == EAGAIN { return true }
        if failure == EINTR { return nil }
        throw POSIXError(.init(rawValue: failure) ?? .EIO)
    }

    static func run<Value: Sendable>(directory: URL?, agentID: UUID,
                                    lane: AgentExecutionLane, priority: Bool, priorityLease: PriorityLease?,
                                    supersede: @escaping @Sendable () async -> Void,
                                    abort: @escaping @Sendable () async -> Void,
                                    operation: @Sendable () async throws -> Value) async throws -> Value {
        guard let directory else { return try await operation() }
        try Task.checkCancellation()
        let fd = try openFile(directory: directory, agentID: agentID, suffix: ".lock")
        defer { Darwin.close(fd) }
        let observer = lane == .background ? try openFile(directory: directory, agentID: agentID, suffix: ".priority") : -1
        defer { if observer >= 0 { Darwin.close(observer) } }
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                if lane == .background && !priority {
                    do {
                        if try hasPriorityWaiter(fd: observer) != false {
                            flock(fd, LOCK_UN)
                            try await Task.sleep(for: .milliseconds(50))
                            continue
                        }
                    } catch { flock(fd, LOCK_UN); throw error }
                }
                break
            }
            let failure = errno
            guard failure == EWOULDBLOCK || failure == EAGAIN || failure == EINTR else {
                throw POSIXError(.init(rawValue: failure) ?? .EIO)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        defer { flock(fd, LOCK_UN) }
        priorityLease?.release()
        try Task.checkCancellation()
        // Once admitted, priority work must finish before a later priority
        // submission, even when its execution lane is background.
        let monitor: Task<Void, Never>? = lane == .background && !priority ? Task {
            while !Task.isCancelled {
                do {
                    if try hasPriorityWaiter(fd: observer) == true { await supersede(); return }
                    try await Task.sleep(for: .milliseconds(50))
                } catch {
                    if !Task.isCancelled { await abort() }
                    return
                }
            }
        } : nil
        do {
            let value = try await operation()
            monitor?.cancel()
            await monitor?.value
            return value
        } catch {
            monitor?.cancel()
            await monitor?.value
            throw error
        }
    }
}
