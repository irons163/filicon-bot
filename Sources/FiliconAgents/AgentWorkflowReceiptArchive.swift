import CryptoKit
import Darwin
import Foundation

/// A committed prefix in one append-only receipt shard. Bytes beyond this
/// prefix are an interrupted, uncommitted write and are ignored on reads.
struct AgentWorkflowReceiptArchiveShard: Codable, Sendable {
    var bytes: Int
    var count: Int
    var digest: String
}

struct AgentWorkflowReceiptArchiveManifest: Codable, Sendable {
    var id: UUID
    var shards: [String: AgentWorkflowReceiptArchiveShard]
    // The original shard remains at its existing filename. Later segments
    // are numbered from one and committed in this manifest.
    var segments: [String: [AgentWorkflowReceiptArchiveShard]]? = nil
}

private struct ArchivedWorkflowReceipt: Codable {
    var key: String
    var receipt: AgentWorkflowEventReceipt
}

/// Caller holds the run store's cross-process lock. Only receipts without
/// pending targets may move here; the run document remains the commit point.
struct AgentWorkflowReceiptArchive {
    static let maximumShardBytes = 128 * 1_024 * 1_024
    let store: URL
    let fileManager: FileManager

    static func directoryName(store: URL, id: UUID) -> String {
        let digest = SHA256.hash(data: Data(store.lastPathComponent.utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        return ".workflow-receipts.\(digest).\(id.uuidString)"
    }

    private func directoryName(_ id: UUID) -> String {
        Self.directoryName(store: store, id: id)
    }

    private func directory(_ id: UUID, create: Bool) throws -> Int32 {
        let parent = open(store.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw failure() }
        defer { close(parent) }
        let name = directoryName(id)
        if create {
            guard mkdirat(parent, name, mode_t(0o700)) == 0 else { throw failure() }
            let path = store.deletingLastPathComponent().appendingPathComponent(name).path
            try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: path)
            guard fsync(parent) == 0 else { throw failure() }
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd); throw AgentWorkflowError.persistenceUnsafe
        }
        return fd
    }

    private func file(_ name: String, directory: Int32, create: Bool, id: UUID) throws -> Int32 {
        let flags = (create ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC
        let fd = openat(directory, name, flags, mode_t(0o600))
        guard fd >= 0 else { throw failure() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o077 == 0 else {
            close(fd); throw AgentWorkflowError.persistenceUnsafe
        }
        if create {
            do {
                let path = store.deletingLastPathComponent().appendingPathComponent(directoryName(id)).appendingPathComponent(name).path
                try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: path)
            } catch { close(fd); throw error }
        }
        return fd
    }

    private func failure() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func read(_ fd: Int32, length: Int) throws -> Data {
        guard (0...maximumShardBytes).contains(length) else { throw AgentWorkflowError.malformed("workflow receipt archive") }
        var result = Data(count: length)
        try result.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < length {
                try Task.checkCancellation()
                let n = pread(fd, buffer.baseAddress!.advanced(by: offset), length - offset, off_t(offset))
                if n < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }
                guard n > 0 else { throw AgentWorkflowError.malformed("workflow receipt archive") }
                offset += n
            }
        }
        return result
    }

    private func segmentName(_ shard: String, _ index: Int) -> String {
        index == 0 ? shard : "\(shard).\(index)"
    }

    private func contents(shard: String, index: Int, snapshot: AgentWorkflowReceiptArchiveShard?, directory: Int32,
                          id: UUID, sequence: UInt64, matching: Set<String>) throws -> (Data, Int, [String: AgentWorkflowEventReceipt]) {
        guard let snapshot else { return (Data(), 0, [:]) }
        guard snapshot.bytes > 0, snapshot.bytes <= Self.maximumShardBytes, snapshot.count > 0 else {
            throw AgentWorkflowError.malformed("workflow receipt archive")
        }
        let fd = try file(segmentName(shard, index), directory: directory, create: false, id: id)
        defer { close(fd) }
        let data = try Self.read(fd, length: snapshot.bytes)
        guard data.last == 0x0a, hash(data) == snapshot.digest else { throw AgentWorkflowError.malformed("workflow receipt archive") }
        var seen = Set<String>()
        var matched: [String: AgentWorkflowEventReceipt] = [:]
        let decoder = JSONDecoder()
        for line in data.split(separator: 0x0a, omittingEmptySubsequences: false).dropLast() {
            if seen.count.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let record = try decoder.decode(ArchivedWorkflowReceipt.self, from: Data(line))
            let receipt = record.receipt
            guard record.key.count == 64, record.key.hasPrefix(shard),
                  record.key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  receipt.contentDigest.utf8.count == 64,
                  receipt.contentDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !receipt.accountID.isEmpty, receipt.accountID.utf8.count <= 1_024,
                  !receipt.trigger.isEmpty, receipt.trigger.count <= 128,
                  receipt.sequence > 0, receipt.sequence <= sequence,
                  receipt.owner == nil, receipt.pending.isEmpty,
                  seen.insert(record.key).inserted else {
                throw AgentWorkflowError.malformed("workflow receipt archive")
            }
            if matching.contains(record.key) { matched[record.key] = receipt }
        }
        guard seen.count == snapshot.count else { throw AgentWorkflowError.malformed("workflow receipt archive") }
        return (data, seen.count, matched)
    }

    func receipt(_ key: String, manifest: AgentWorkflowReceiptArchiveManifest?, sequence: UInt64) throws -> AgentWorkflowEventReceipt? {
        guard let manifest else { return nil }
        let shard = String(key.prefix(2))
        let directory = try directory(manifest.id, create: false); defer { close(directory) }
        guard let snapshot = manifest.shards[shard] else { return nil }
        let snapshots = [snapshot] + (manifest.segments?[shard] ?? [])
        var found: AgentWorkflowEventReceipt?
        for (index, snapshot) in snapshots.enumerated() {
            let matches = try contents(shard: shard, index: index, snapshot: snapshot, directory: directory,
                                       id: manifest.id, sequence: sequence, matching: [key]).2
            if let receipt = matches[key] {
                guard found == nil else { throw AgentWorkflowError.malformed("workflow receipt archive") }
                found = receipt
            }
        }
        return found
    }

    private func appendBytes(_ data: Data, previousBytes: Int, name: String, directory: Int32, id: UUID) throws {
        let fd = try file(name, directory: directory, create: true, id: id)
        do {
            guard ftruncate(fd, off_t(previousBytes)) == 0,
                  lseek(fd, off_t(previousBytes), SEEK_SET) >= 0 else { throw failure() }
            try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                var offset = previousBytes
                while offset < data.count {
                    try Task.checkCancellation()
                    let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), data.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw failure() }
                    offset += n
                }
            }
            guard fsync(fd) == 0, fsync(directory) == 0 else { throw failure() }
            close(fd)
        } catch { close(fd); throw error }
    }

    func append(_ receipts: [(String, AgentWorkflowEventReceipt)], manifest: AgentWorkflowReceiptArchiveManifest?,
                sequence: UInt64, maximumBytes: Int = Self.maximumShardBytes) throws -> AgentWorkflowReceiptArchiveManifest {
        guard maximumBytes > 0, maximumBytes <= Self.maximumShardBytes else { throw AgentWorkflowError.boundsExceeded("workflow receipt archive shard") }
        var result = manifest ?? .init(id: UUID(), shards: [:])
        let directory = try directory(result.id, create: manifest == nil); defer { close(directory) }
        let groups = Dictionary(grouping: receipts, by: { String($0.0.prefix(2)) })
        for shard in groups.keys.sorted() {
            try Task.checkCancellation()
            let selected = groups[shard]!.sorted(by: { $0.1.sequence < $1.1.sequence })
            let incomingKeys = Set(selected.map(\.0))
            guard incomingKeys.count == selected.count else { throw AgentWorkflowError.malformed("workflow receipt archive") }
            let snapshots = result.shards[shard].map { [$0] + (result.segments?[shard] ?? []) } ?? []
            var activeData = Data(), activeCount = 0
            for (index, snapshot) in snapshots.enumerated() {
                let (data, count, matches) = try contents(shard: shard, index: index, snapshot: snapshot, directory: directory,
                                                          id: result.id, sequence: sequence, matching: incomingKeys)
                guard matches.isEmpty else { throw AgentWorkflowError.malformed("workflow receipt archive") }
                if index == snapshots.count - 1 { activeData = data; activeCount = count }
            }
            var activeIndex = max(0, snapshots.count - 1)
            var previousBytes = activeData.count
            func commitActive() throws {
                guard activeData.count > previousBytes else { return }
                try appendBytes(activeData, previousBytes: previousBytes, name: segmentName(shard, activeIndex),
                                directory: directory, id: result.id)
                let snapshot = AgentWorkflowReceiptArchiveShard(bytes: activeData.count, count: activeCount, digest: hash(activeData))
                if activeIndex == 0 {
                    result.shards[shard] = snapshot
                } else {
                    var segmentMap = result.segments ?? [:]
                    var extra = segmentMap[shard] ?? []
                    if activeIndex == extra.count + 1 { extra.append(snapshot) }
                    else if activeIndex <= extra.count { extra[activeIndex - 1] = snapshot }
                    else { throw AgentWorkflowError.malformed("workflow receipt archive") }
                    segmentMap[shard] = extra
                    result.segments = segmentMap
                }
                previousBytes = activeData.count
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            for (index, item) in selected.enumerated() {
                if index.isMultiple(of: 1_024) { try Task.checkCancellation() }
                let (key, receipt) = item
                guard receipt.owner == nil, receipt.pending.isEmpty else {
                    throw AgentWorkflowError.malformed("workflow receipt archive")
                }
                var line = try encoder.encode(ArchivedWorkflowReceipt(key: key, receipt: receipt)); line.append(0x0a)
                guard line.count <= maximumBytes else { throw AgentWorkflowError.boundsExceeded("workflow receipt archive shard") }
                if activeData.count > maximumBytes - line.count {
                    try commitActive()
                    activeIndex += 1
                    activeData = Data(); activeCount = 0; previousBytes = 0
                }
                activeData.append(line); activeCount += 1
            }
            try commitActive()
        }
        return result
    }
}
