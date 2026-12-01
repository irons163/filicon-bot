import Darwin
import Foundation

/// Captures one bounded, stable archive in a private directory. The original
/// path is never reopened during archive inspection or extraction.
enum PluginArchiveSnapshot {
    static func withSnapshot<T: Sendable>(source: URL, operation: @Sendable (URL) async throws -> T) async throws -> T {
        guard source.isFileURL else { throw PluginError.invalidManifest("archive must be a regular file") }
        let lower = source.lastPathComponent.lowercased()
        let suffix: String
        if lower.hasSuffix(".zip") { suffix = ".zip" }
        else if lower.hasSuffix(".tar.gz") { suffix = ".tar.gz" }
        else if lower.hasSuffix(".tgz") { suffix = ".tgz" }
        else { throw PluginError.invalidManifest("only .zip, .tar.gz, and .tgz plugin archives are supported") }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let inputFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard inputFD >= 0 else { throw PluginError.invalidManifest("archive must be a regular file") }
        let input = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(inputFD, &before) == 0, (before.st_mode & S_IFMT) == S_IFREG, before.st_size >= 0 else {
            throw PluginError.invalidManifest("archive must be a regular file")
        }
        guard before.st_size <= pluginArchiveMaximumBytes else { throw PluginError.archiveTooLarge }

        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "FiliconArchive-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(directory.path, 0o700) == 0 else { throw PluginError.invalidManifest("cannot create archive snapshot directory") }
        defer { try? manager.removeItem(at: directory) }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw PluginError.invalidManifest("archive snapshot directory is unsafe") }
        defer { close(directoryFD) }
        let name = "archive\(suffix)"
        let outputFD = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else { throw PluginError.invalidManifest("cannot create archive snapshot") }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        defer { try? output.close() }
        var copied: Int64 = 0
        while true {
            try Task.checkCancellation()
            let length = try autoreleasepool { () throws -> Int in
                let chunk = try input.read(upToCount: 256 * 1_024) ?? Data()
                guard !chunk.isEmpty else { return 0 }
                copied += Int64(chunk.count)
                guard copied <= pluginArchiveMaximumBytes else { throw PluginError.archiveTooLarge }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            if length == 0 { break }
        }
        var after = stat()
        guard fstat(inputFD, &after) == 0, after.st_dev == before.st_dev, after.st_ino == before.st_ino,
              after.st_size == before.st_size, copied == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
            throw PluginError.invalidManifest("archive changed during capture")
        }
        try output.synchronize()
        try output.close()
        try Task.checkCancellation()
        let result = try await operation(directory.appending(path: name))
        try Task.checkCancellation()
        return result
    }
}
