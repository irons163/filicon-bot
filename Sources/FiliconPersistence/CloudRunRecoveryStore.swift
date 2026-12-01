import Foundation
import CryptoKit
import Darwin
import CSQLite

public enum CloudRunRecoveryError: LocalizedError, Sendable, Equatable {
    case unsafeStorage
    case invalidRecord
    case staleRecord
    case closedLease
    case pendingStartExists

    public var errorDescription: String? {
        switch self {
        case .unsafeStorage: "Cloud recovery storage is unavailable or unsafe."
        case .invalidRecord: "A cloud recovery record is invalid."
        case .staleRecord: "A saved cloud recovery record has changed."
        case .closedLease: "Cloud recovery ownership has expired."
        case .pendingStartExists: "A cloud start for this agent is still in progress or needs review."
        }
    }
}

enum CloudRunRecoveryCheckpoint: Sendable {
    case importAfterRecord
    case transferAfterDestination
    case startAfterRecord
}

/// A kernel-held slot lease. The lock file is deliberately never removed:
/// removing it could create a second inode while another process holds it.
public final class CloudRunRecoveryLease: @unchecked Sendable {
    public let key: String
    fileprivate let owner: CloudRunRecoveryStore
    private let descriptor: Int32
    private let registryKey: String
    fileprivate let lock = NSLock()
    fileprivate var active = true

    fileprivate init(key: String, owner: CloudRunRecoveryStore, descriptor: Int32, registryKey: String) {
        self.key = key; self.owner = owner; self.descriptor = descriptor; self.registryKey = registryKey
    }

    fileprivate func releaseLocked() {
        guard active else { return }
        active = false
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
        CloudRunRecoveryStore.releaseProcessClaim(registryKey)
    }

    deinit { lock.withLock { releaseLocked() } }
}

/// A durable authority for opaque cloud-run IDs. Each slot has a lifetime
/// process lock; SQLite transactions serialize and persist state changes.
/// Preference migration records a permanent receipt in the same transaction
/// as the ID, preventing an old preference value from resurrecting a run.
public final class CloudRunRecoveryStore: @unchecked Sendable {
    private static let processLock = NSLock()
    private nonisolated(unsafe) static var processClaims = Set<String>()
    private let database: SQLiteDatabase
    private let databaseLock = NSLock()
    private let directoryURL: URL
    private let directoryFD: Int32
    private let checkpoint: @Sendable (CloudRunRecoveryCheckpoint) throws -> Void

    public convenience init(rootURL: URL) throws {
        try self.init(rootURL: rootURL, checkpoint: { _ in })
    }

    init(rootURL: URL, checkpoint: @escaping @Sendable (CloudRunRecoveryCheckpoint) throws -> Void) throws {
        let directory = rootURL.appending(path: ".cloud-run-recovery", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw CloudRunRecoveryError.unsafeStorage }
        var directoryInfo = stat()
        guard fstat(dir, &directoryInfo) == 0, (directoryInfo.st_mode & S_IFMT) == S_IFDIR,
              directoryInfo.st_uid == getuid(), fchmod(dir, 0o700) == 0 else {
            close(dir); throw CloudRunRecoveryError.unsafeStorage
        }
        let fd = openat(dir, "runs.sqlite", O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        var info = stat()
        guard fd >= 0 else { close(dir); throw CloudRunRecoveryError.unsafeStorage }
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), fchmod(fd, 0o600) == 0 else {
            close(fd); close(dir); throw CloudRunRecoveryError.unsafeStorage
        }
        close(fd)
        do {
            let db = try SQLiteDatabase(url: directory.appending(path: "runs.sqlite"))
            try db.configure()
            try db.execute("PRAGMA synchronous = FULL", operation: "configure cloud recovery durability")
            try db.execute("CREATE TABLE IF NOT EXISTS cloud_runs(key TEXT PRIMARY KEY NOT NULL, remote_id TEXT NOT NULL) STRICT", operation: "create cloud recovery records")
            try db.execute("CREATE TABLE IF NOT EXISTS cloud_preference_receipts(key TEXT PRIMARY KEY NOT NULL, remote_id TEXT NOT NULL) STRICT", operation: "create cloud preference receipts")
            try db.execute("CREATE TABLE IF NOT EXISTS cloud_pending_starts(key TEXT PRIMARY KEY NOT NULL, request_id TEXT NOT NULL) STRICT", operation: "create pending cloud starts")
            self.database = db
            self.directoryURL = directory.standardizedFileURL.resolvingSymlinksInPath()
            self.directoryFD = dir
            self.checkpoint = checkpoint
        } catch {
            close(dir)
            throw error
        }
    }

    deinit { close(directoryFD) }

    private static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 1_024 && !key.unicodeScalars.contains(where: { $0.value == 0 })
    }

    private static func validRemoteID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 256 && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.:")).contains($0)
        }
    }

    private static func requireValid(key: String, remoteID: String? = nil) throws {
        guard validKey(key), remoteID.map(validRemoteID) ?? true else { throw CloudRunRecoveryError.invalidRecord }
    }

    fileprivate static func releaseProcessClaim(_ key: String) {
        processLock.withLock { _ = processClaims.remove(key) }
    }

    /// The slot remains exclusively owned until `finish` succeeds or the lease
    /// is released. A crashed process automatically releases the kernel lock.
    public func claim(key: String, expectedRemoteID: String?) throws -> CloudRunRecoveryLease? {
        try Self.requireValid(key: key, remoteID: expectedRemoteID)
        guard let lease = try acquire(key: key) else { return nil }
        do {
            let matches = try databaseLock.withLock {
                try valueLocked(for: key) == expectedRemoteID && pendingStartLocked(for: key) == nil
            }
            guard matches else { lease.lock.withLock { lease.releaseLocked() }; return nil }
            return lease
        } catch {
            lease.lock.withLock { lease.releaseLocked() }
            throw error
        }
    }

    public func value(for key: String) throws -> String? {
        try Self.requireValid(key: key)
        return try databaseLock.withLock { try valueLocked(for: key) }
    }

    public func validate(_ lease: CloudRunRecoveryLease, key: String, expectedRemoteID: String?) throws {
        try Self.requireValid(key: key, remoteID: expectedRemoteID)
        try withLease(lease) {
            guard lease.key == key, try databaseLock.withLock({
                try valueLocked(for: key) == expectedRemoteID && pendingStartLocked(for: key) == nil
            }) else {
                throw CloudRunRecoveryError.staleRecord
            }
        }
    }

    public func importedPreferenceValue(for key: String) throws -> String? {
        try Self.requireValid(key: key)
        return try databaseLock.withLock { try receiptLocked(key: key) }
    }

    public func entries(prefix: String) throws -> [String: String] {
        guard Self.validKey(prefix) else { throw CloudRunRecoveryError.invalidRecord }
        return try databaseLock.withLock {
            let query = try database.prepare("SELECT key, remote_id FROM cloud_runs WHERE substr(key,1,?)=? ORDER BY key", operation: "list cloud recovery records")
            try query.bind(prefix.unicodeScalars.count, at: 1); try query.bind(prefix, at: 2)
            var result: [String: String] = [:]
            while try query.step() == SQLITE_ROW {
                let key = query.text(0), value = query.text(1)
                try Self.requireValid(key: key, remoteID: value)
                result[key] = value
            }
            return result
        }
    }

    public func record(_ remoteID: String, using lease: CloudRunRecoveryLease) throws {
        try Self.requireValid(key: lease.key, remoteID: remoteID)
        try withLease(lease) {
            try databaseLock.withLock { try setMatchingLocked(key: lease.key, remoteID: remoteID) }
        }
    }

    /// Persist only an opaque request identifier before the start request is sent.
    public func prepareStart(_ requestID: UUID, using lease: CloudRunRecoveryLease) throws {
        try prepareStart(requestID, using: lease, scopePrefix: nil, agentID: nil)
    }

    /// Serialize starts for one agent across credential rotations in the same scope.
    public func prepareStart(_ requestID: UUID, using lease: CloudRunRecoveryLease,
                             scopePrefix: String, agentID: UUID) throws {
        try prepareStart(requestID, using: lease, scopePrefix: scopePrefix, agentID: agentID as UUID?)
    }

    private func prepareStart(_ requestID: UUID, using lease: CloudRunRecoveryLease,
                              scopePrefix: String?, agentID: UUID?) throws {
        if let scopePrefix, let agentID {
            guard Self.validKey(scopePrefix), Self.matchesPendingGroup(lease.key, prefix: scopePrefix, agentID: agentID) else {
                throw CloudRunRecoveryError.invalidRecord
            }
        }
        try withLease(lease) {
            try databaseLock.withLock {
                try database.transaction("prepare cloud start") {
                    guard try valueLocked(for: lease.key) == nil,
                          try pendingStartLocked(for: lease.key) == nil else { throw CloudRunRecoveryError.staleRecord }
                    if let scopePrefix, let agentID {
                        let existing = try database.prepare("SELECT key FROM cloud_pending_starts WHERE substr(key,1,?)=?", operation: "check pending cloud starts")
                        try existing.bind(scopePrefix.unicodeScalars.count, at: 1); try existing.bind(scopePrefix, at: 2)
                        while try existing.step() == SQLITE_ROW {
                            if Self.matchesPendingGroup(existing.text(0), prefix: scopePrefix, agentID: agentID) {
                                throw CloudRunRecoveryError.pendingStartExists
                            }
                        }
                    }
                    let query = try database.prepare("INSERT INTO cloud_pending_starts(key,request_id) VALUES(?,?)", operation: "save pending cloud start")
                    try query.bind(lease.key, at: 1); try query.bind(requestID.uuidString.lowercased(), at: 2); _ = try query.step()
                }
            }
        }
    }

    /// Move the request marker to its acknowledged run ID atomically.
    public func recordStarted(_ remoteID: String, requestID: UUID, using lease: CloudRunRecoveryLease) throws {
        try Self.requireValid(key: lease.key, remoteID: remoteID)
        try withLease(lease) {
            try databaseLock.withLock {
                try database.transaction("acknowledge cloud start") {
                    guard try pendingStartLocked(for: lease.key) == requestID else { throw CloudRunRecoveryError.staleRecord }
                    try setMatchingLocked(key: lease.key, remoteID: remoteID, allowPending: true)
                    try checkpoint(.startAfterRecord)
                    try deletePendingStartLocked(key: lease.key)
                }
            }
        }
    }

    /// Only a definitely local rejection can retire a marker without a run ID.
    public func discardPreparedStart(_ requestID: UUID, using lease: CloudRunRecoveryLease) throws {
        try withLease(lease) {
            try databaseLock.withLock {
                try database.transaction("discard local cloud start") {
                    guard try pendingStartLocked(for: lease.key) == requestID else { throw CloudRunRecoveryError.staleRecord }
                    try deletePendingStartLocked(key: lease.key)
                }
            }
        }
    }

    public func pendingStarts(prefix: String) throws -> [String: UUID] {
        guard Self.validKey(prefix) else { throw CloudRunRecoveryError.invalidRecord }
        return try databaseLock.withLock {
            let query = try database.prepare("SELECT p.key,p.request_id,r.key FROM cloud_pending_starts p LEFT JOIN cloud_runs r ON r.key=p.key WHERE substr(p.key,1,?)=? ORDER BY p.key", operation: "list pending cloud starts")
            try query.bind(prefix.unicodeScalars.count, at: 1); try query.bind(prefix, at: 2)
            var result: [String: UUID] = [:]
            while try query.step() == SQLITE_ROW {
                let key = query.text(0), raw = query.text(1)
                try Self.requireValid(key: key)
                guard query.text(2).isEmpty, let id = UUID(uuidString: raw), raw == id.uuidString.lowercased() else {
                    throw CloudRunRecoveryError.invalidRecord
                }
                result[key] = id
            }
            return result
        }
    }

    /// Nil means another process still owns the request; false means it changed.
    public func acknowledgePendingStart(key: String, requestID: UUID) throws -> Bool? {
        try Self.requireValid(key: key)
        guard let lease = try acquire(key: key) else { return nil }
        defer { lease.lock.withLock { lease.releaseLocked() } }
        return try databaseLock.withLock {
            try database.transaction("acknowledge reviewed cloud start") {
                guard try valueLocked(for: key) == nil else { throw CloudRunRecoveryError.invalidRecord }
                guard try pendingStartLocked(for: key) == requestID else { return false }
                try deletePendingStartLocked(key: key)
                return true
            }
        }
    }

    public func canReviewPendingStart(key: String, requestID: UUID) throws -> Bool {
        try Self.requireValid(key: key)
        guard let lease = try acquire(key: key) else { return false }
        defer { lease.lock.withLock { lease.releaseLocked() } }
        return try databaseLock.withLock {
            guard try valueLocked(for: key) == nil else { throw CloudRunRecoveryError.invalidRecord }
            return try pendingStartLocked(for: key) == requestID
        }
    }

    /// Failure leaves the lease held, allowing the caller to retry or explicitly
    /// release it without falsely treating an uncommitted deletion as durable.
    public func finish(_ lease: CloudRunRecoveryLease, clear: Bool, preserving remoteID: String? = nil) throws {
        try Self.requireValid(key: lease.key, remoteID: remoteID)
        try withLease(lease) {
            try databaseLock.withLock {
                if clear {
                    try database.transaction("finish cloud recovery") {
                        try deleteLocked(key: lease.key)
                        try deletePendingStartLocked(key: lease.key)
                    }
                }
                else if let remoteID { try setMatchingLocked(key: lease.key, remoteID: remoteID) }
            }
            lease.releaseLocked()
        }
    }

    /// Copies each preference and its migration receipt in one transaction.
    /// Keys currently owned by another process are omitted for a later retry.
    /// Callers may remove only the returned preference keys after this commits.
    public func importPreferences(_ preferences: [String: String]) throws -> Set<String> {
        var completed = Set<String>()
        for (key, value) in preferences.sorted(by: { $0.key < $1.key }) {
            try Self.requireValid(key: key, remoteID: value)
            if let receipt = try databaseLock.withLock({ try receiptLocked(key: key) }) {
                guard receipt == value else { throw CloudRunRecoveryError.staleRecord }
                completed.insert(key)
                continue
            }
            guard let lease = try acquire(key: key) else { continue }
            defer { lease.lock.withLock { lease.releaseLocked() } }
            try databaseLock.withLock {
                try database.transaction("import cloud recovery preference") {
                    if let receipt = try receiptLocked(key: key) {
                        guard receipt == value else { throw CloudRunRecoveryError.staleRecord }
                        return
                    }
                    guard try pendingStartLocked(for: key) == nil else { throw CloudRunRecoveryError.staleRecord }
                    if let current = try valueLocked(for: key), current != value { throw CloudRunRecoveryError.staleRecord }
                    if try valueLocked(for: key) == nil { try setLocked(key: key, remoteID: value) }
                    try checkpoint(.importAfterRecord)
                    let receipt = try database.prepare("INSERT INTO cloud_preference_receipts(key,remote_id) VALUES(?,?)", operation: "record cloud preference migration")
                    try receipt.bind(key, at: 1); try receipt.bind(value, at: 2); _ = try receipt.step()
                }
            }
            completed.insert(key)
        }
        return completed
    }

    /// Atomically moves a reviewed record to a new scoped slot. A source or
    /// destination owned by another process cannot be transferred.
    public func transfer(sourceKey: String, expectedRemoteID: String, destinationKey: String) throws -> Bool? {
        try Self.requireValid(key: sourceKey, remoteID: expectedRemoteID)
        try Self.requireValid(key: destinationKey)
        guard sourceKey != destinationKey else { throw CloudRunRecoveryError.invalidRecord }
        var leases: [CloudRunRecoveryLease] = []
        defer { for lease in leases { lease.lock.withLock { lease.releaseLocked() } } }
        for key in [sourceKey, destinationKey].sorted() {
            guard let lease = try acquire(key: key) else { return nil }
            leases.append(lease)
        }
        return try databaseLock.withLock {
            try database.transaction("transfer reviewed cloud run") {
                guard try pendingStartLocked(for: sourceKey) == nil,
                      try pendingStartLocked(for: destinationKey) == nil else { return nil }
                guard try valueLocked(for: sourceKey) == expectedRemoteID else { return nil }
                let existing = try valueLocked(for: destinationKey)
                guard existing == nil || existing == expectedRemoteID else { return nil }
                if existing == nil { try setLocked(key: destinationKey, remoteID: expectedRemoteID) }
                try checkpoint(.transferAfterDestination)
                try deleteLocked(key: sourceKey)
                return existing == nil
            }
        }
    }

    private func withLease<T>(_ lease: CloudRunRecoveryLease, _ operation: () throws -> T) throws -> T {
        try lease.lock.withLock {
            guard lease.active, lease.owner === self else { throw CloudRunRecoveryError.closedLease }
            return try operation()
        }
    }

    private static func matchesPendingGroup(_ key: String, prefix: String, agentID: UUID) -> Bool {
        guard key.hasPrefix(prefix) else { return false }
        let parts = key.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[1] == agentID.uuidString.lowercased(),
              let taskID = UUID(uuidString: String(parts[2])), parts[2] == taskID.uuidString.lowercased() else { return false }
        let binding = parts[0]
        return binding == "anonymous" || (binding.count == 64 && binding.allSatisfy {
            $0.isASCII && ($0.isNumber || ("a"..."f").contains(String($0)))
        })
    }

    private func acquire(key: String) throws -> CloudRunRecoveryLease? {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = "lease.\(digest)"
        let registryKey = directoryURL.appending(path: name).path
        guard Self.processLock.withLock({ Self.processClaims.insert(registryKey).inserted }) else { return nil }
        let fd = openat(directoryFD, name, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { Self.releaseProcessClaim(registryKey); throw CloudRunRecoveryError.unsafeStorage }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), fchmod(fd, 0o600) == 0 else {
            close(fd); Self.releaseProcessClaim(registryKey); throw CloudRunRecoveryError.unsafeStorage
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd); Self.releaseProcessClaim(registryKey)
            if code == EWOULDBLOCK || code == EAGAIN { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return CloudRunRecoveryLease(key: key, owner: self, descriptor: fd, registryKey: registryKey)
    }

    private func valueLocked(for key: String) throws -> String? {
        let query = try database.prepare("SELECT remote_id FROM cloud_runs WHERE key=?", operation: "load cloud recovery record")
        try query.bind(key, at: 1)
        guard try query.step() == SQLITE_ROW else { return nil }
        let value = query.text(0)
        try Self.requireValid(key: key, remoteID: value)
        return value
    }

    private func receiptLocked(key: String) throws -> String? {
        let query = try database.prepare("SELECT remote_id FROM cloud_preference_receipts WHERE key=?", operation: "check cloud preference migration")
        try query.bind(key, at: 1)
        guard try query.step() == SQLITE_ROW else { return nil }
        let value = query.text(0)
        try Self.requireValid(key: key, remoteID: value)
        return value
    }

    private func pendingStartLocked(for key: String) throws -> UUID? {
        let query = try database.prepare("SELECT request_id FROM cloud_pending_starts WHERE key=?", operation: "load pending cloud start")
        try query.bind(key, at: 1)
        guard try query.step() == SQLITE_ROW else { return nil }
        let raw = query.text(0)
        guard let value = UUID(uuidString: raw), raw == value.uuidString.lowercased() else { throw CloudRunRecoveryError.invalidRecord }
        return value
    }

    private func deletePendingStartLocked(key: String) throws {
        let query = try database.prepare("DELETE FROM cloud_pending_starts WHERE key=?", operation: "remove pending cloud start")
        try query.bind(key, at: 1); _ = try query.step()
    }

    private func setMatchingLocked(key: String, remoteID: String, allowPending: Bool = false) throws {
        if !allowPending, try pendingStartLocked(for: key) != nil { throw CloudRunRecoveryError.staleRecord }
        if let current = try valueLocked(for: key) {
            guard current == remoteID else { throw CloudRunRecoveryError.staleRecord }
            return
        }
        try setLocked(key: key, remoteID: remoteID)
    }

    private func setLocked(key: String, remoteID: String) throws {
        let query = try database.prepare("INSERT INTO cloud_runs(key,remote_id) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET remote_id=excluded.remote_id", operation: "save cloud recovery record")
        try query.bind(key, at: 1); try query.bind(remoteID, at: 2); _ = try query.step()
    }

    private func deleteLocked(key: String) throws {
        let query = try database.prepare("DELETE FROM cloud_runs WHERE key=?", operation: "retire cloud recovery record")
        try query.bind(key, at: 1); _ = try query.step()
    }
}
