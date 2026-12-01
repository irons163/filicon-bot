import Foundation
import Dispatch
import Darwin

/// Serializes complete JSON-RPC lines without blocking the transport actor.
/// Closing the writer stops active I/O and prevents queued writes from starting.
final class MCPStdioWriter: @unchecked Sendable {
    private let gate = MCPConfigurationMutationGate()
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.filicon.mcp.stdio-write")
    private let descriptor: Int32
    private let channel: DispatchIO
    private var closed = false
    private var active = false
    private var activeID: UUID?

    init(fileHandle: FileHandle) throws {
        let descriptor = dup(fileHandle.fileDescriptor)
        guard descriptor >= 0 else { throw MCPError.unavailable("Unable to open MCP stdin.") }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1,
              fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1,
              fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1 else {
            Darwin.close(descriptor)
            throw MCPError.unavailable("Unable to configure MCP stdin.")
        }
        self.descriptor = descriptor
        channel = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in
            Darwin.close(descriptor)
        }
    }

    /// `onHandoff` runs under the authority and writer locks and may only
    /// record synchronous state; it must not reenter the writer or a fence.
    func write(_ data: Data, authority: MCPReplyAuthority? = nil,
               onHandoff: (@Sendable () -> Void)? = nil,
               onCompletion: (@Sendable (Bool) -> Void)? = nil) async throws {
        let id = UUID()
        try await gate.run { [self] in try await writeLine(data, authority: authority, id: id, onHandoff: onHandoff, onCompletion: onCompletion) }
    }

    private func writeLine(_ data: Data, authority: MCPReplyAuthority?, id: UUID,
                           onHandoff: (@Sendable () -> Void)?, onCompletion: (@Sendable (Bool) -> Void)?) async throws {
        try Task.checkCancellation()
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                do {
                    try (authority ?? MCPReplyAuthority()).commit {
                        lock.lock()
                        guard !closed, !Task.isCancelled else {
                            lock.unlock(); continuation.resume(throwing: MCPError.cancelled); return
                        }
                        active = true
                        activeID = id
                        onHandoff?()
                        channel.write(offset: 0, data: bytes, queue: queue) { [self] done, remainder, error in
                            guard done else { return }
                            lock.lock(); active = false; activeID = nil; lock.unlock()
                            let succeeded = error == 0 && (remainder?.count ?? 0) == 0
                            onCompletion?(succeeded)
                            if !succeeded {
                                continuation.resume(throwing: MCPError.unavailable("MCP stdin write failed."))
                            } else { continuation.resume() }
                        }
                        lock.unlock()
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: { self.closeIfActive(id) }
        try Task.checkCancellation()
    }

    private func closeIfActive(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, activeID == id else { return }
        closed = true
        channel.close(flags: .stop)
    }

    /// Optionally attempts one atomic, nonblocking cancellation notification
    /// before closing. No other line can begin between that attempt and close.
    func close(cancellation: Data? = nil) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        let flags = fcntl(descriptor, F_GETFL)
        if let cancellation, cancellation.count <= 512, !active,
           flags != -1, flags & O_NONBLOCK != 0 {
            _ = cancellation.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress, bytes.count)
            }
        }
        closed = true
        channel.close(flags: .stop)
        lock.unlock()
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
}
