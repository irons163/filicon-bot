import Foundation
import Dispatch
import Darwin

/// Delivers one bounded chunk at a time and waits for its consumer before
/// reading again, preserving pipe order without an unbounded task backlog.
final class MCPStdioReader: @unchecked Sendable {
    enum Event: Sendable { case data(Data), eof, failure }
    private let lock = NSLock()
    private let queue: DispatchQueue
    private let descriptor: Int32
    private let source: DispatchSourceRead
    private let receive: @Sendable (Event) async -> Void
    private var closed = false
    private var suspended = false

    init(fileHandle: FileHandle, label: String, receive: @escaping @Sendable (Event) async -> Void) throws {
        let descriptor = dup(fileHandle.fileDescriptor)
        guard descriptor >= 0 else { throw MCPError.unavailable("Unable to open MCP output.") }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags != -1, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) != -1,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1 else {
            Darwin.close(descriptor)
            throw MCPError.unavailable("Unable to configure MCP output.")
        }
        let queue = DispatchQueue(label: label)
        self.queue = queue; self.descriptor = descriptor; self.receive = receive
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readOne() }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    private func readOne() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        source.suspend(); suspended = true
        lock.unlock()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR || errno == EAGAIN {
            rearm(); return
        }
        let event: Event = count > 0 ? .data(Data(buffer.prefix(count))) : (count == 0 ? .eof : .failure)
        Task { [self] in
            await receive(event)
            switch event { case .data: rearm(); case .eof, .failure: close() }
        }
    }

    private func rearm() {
        lock.lock(); defer { lock.unlock() }
        guard !closed, suspended else { return }
        suspended = false; source.resume()
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true; source.cancel()
        if suspended { suspended = false; source.resume() }
    }
}
