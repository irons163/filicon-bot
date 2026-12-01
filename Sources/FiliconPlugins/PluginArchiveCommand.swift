import Darwin
import Foundation

/// Runs the fixed system archive tools without allowing either output pipe to
/// block the other or accumulate unbounded data. Cancellation and the deadline
/// terminate the child before the caller removes its staging directory.
enum PluginArchiveCommand {
    static func output(executable: URL, arguments: [String], maximumOutputBytes: Int = 32 * 1_024 * 1_024,
                       timeout: TimeInterval = 300) async throws -> String {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            let task = Task.detached(priority: .utility) {
                try run(executable: executable, arguments: arguments, maximumOutputBytes: maximumOutputBytes,
                        timeout: timeout, cancellation: cancellation)
            }
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            cancellation.cancel()
        }
    }

    private static func run(executable: URL, arguments: [String], maximumOutputBytes: Int,
                            timeout: TimeInterval, cancellation: CancellationFlag) throws -> String {
        guard maximumOutputBytes >= 0, timeout.isFinite, timeout > 0 else {
            throw PluginError.invalidManifest("invalid archive tool limits")
        }
        if cancellation.isCancelled { throw CancellationError() }
        let process = Process(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = ["LC_ALL": "C", "LANG": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        defer {
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }

        let handles = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        var descriptors: [pollfd] = []
        for handle in handles {
            let fd = handle.fileDescriptor, flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            descriptors.append(pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0))
        }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data(), diagnostics = Data(), buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while descriptors.contains(where: { $0.fd >= 0 }) || process.isRunning {
            if cancellation.isCancelled { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw PluginError.invalidManifest("archive tool timed out")
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), 250)
            if ready < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            for index in descriptors.indices where descriptors[index].fd >= 0 && descriptors[index].revents != 0 {
                if descriptors[index].revents & Int16(POLLNVAL) != 0 {
                    throw PluginError.invalidManifest("archive tool output became unavailable")
                }
                // Yield back to the deadline and cancellation checks even if
                // one pipe is continuously readable.
                for _ in 0..<8 {
                    let length = buffer.withUnsafeMutableBytes { Darwin.read(descriptors[index].fd, $0.baseAddress, $0.count) }
                    if length == 0 { descriptors[index].fd = -1; break }
                    if length < 0 {
                        if errno == EINTR { continue }
                        if errno == EAGAIN || errno == EWOULDBLOCK { break }
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    if index == 0 {
                        guard length <= maximumOutputBytes - output.count else { throw PluginError.tooManyFiles }
                        output.append(contentsOf: buffer.prefix(length))
                    } else if diagnostics.count < 4_096 {
                        diagnostics.append(contentsOf: buffer.prefix(min(length, 4_096 - diagnostics.count)))
                    }
                }
            }
        }
        if cancellation.isCancelled { throw CancellationError() }
        guard process.terminationStatus == 0 else {
            throw PluginError.invalidManifest("archive tool failed: \(String(decoding: diagnostics, as: UTF8.self))")
        }
        guard let result = String(data: output, encoding: .utf8) else {
            throw PluginError.invalidManifest("archive tool returned invalid UTF-8")
        }
        return result
    }

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isCancelled: Bool { lock.withLock { value } }
        func cancel() { lock.withLock { value = true } }
    }
}
