import Darwin
import Foundation

final class PendingUpdateDownload {
    // The prefix identifies transfers created under this lock protocol.
    static let directoryPrefix = ".pending-download-"

    let directory: URL
    private let descriptor: Int32

    private init(directory: URL, descriptor: Int32) {
        self.directory = directory
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    static func reserve(in root: URL, fileManager: FileManager) throws -> PendingUpdateDownload {
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return try withRootLock(in: root) { rootDescriptor in
            recover(in: root, rootDescriptor: rootDescriptor, fileManager: fileManager)
            let directory = root.appending(path: directoryPrefix + UUID().uuidString, directoryHint: .isDirectory)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
            do {
                let descriptor = try lockDirectory(named: directory.lastPathComponent, under: rootDescriptor)
                return PendingUpdateDownload(directory: directory, descriptor: descriptor)
            } catch {
                try? fileManager.removeItem(at: directory)
                throw error
            }
        }
    }

    static func recover(in root: URL, fileManager: FileManager) {
        try? withRootLock(in: root) { descriptor in
            recover(in: root, rootDescriptor: descriptor, fileManager: fileManager)
        }
    }

    private static func recover(in root: URL, rootDescriptor: Int32, fileManager: FileManager) {
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(directoryPrefix) {
            guard UUID(uuidString: String(name.dropFirst(directoryPrefix.count))) != nil,
                  let descriptor = try? lockDirectory(named: name, under: rootDescriptor) else { continue }
            defer { close(descriptor) }
            try? fileManager.removeItem(at: root.appending(path: name, directoryHint: .isDirectory))
        }
    }

    static func withRootLock<T>(in root: URL, _ operation: (Int32) throws -> T) throws -> T {
        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        // Serialize changes to staging directories across updater processes.
        guard flock(descriptor, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return try operation(descriptor)
    }

    private static func lockDirectory(named name: String, under rootDescriptor: Int32) throws -> Int32 {
        let descriptor = openat(rootDescriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw error
        }
        return descriptor
    }
}
