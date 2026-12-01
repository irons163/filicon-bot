import Darwin
import Dispatch
import Foundation
import FiliconDomain

public struct StorageQuotaRecord: Codable, Hashable, Sendable {
    public let scope: String
    public let key: String
    public let byteCount: Int64
    /// Equal content ids are charged once (for example a SHA-256 CAS id).
    public let contentID: String?
    public let generation: UInt64

    public init(scope: String, key: String, byteCount: Int64, contentID: String? = nil, generation: UInt64) {
        self.scope = scope; self.key = key; self.byteCount = byteCount
        self.contentID = contentID; self.generation = generation
    }

    fileprivate var recordID: String { "\(scope)\u{1f}\(key)" }
    fileprivate var chargeID: String { contentID.map { "cas:\($0)" } ?? "record:\(recordID)" }
}

public struct StorageQuotaReservation: Codable, Equatable, Sendable {
    public let id: UUID
    public let record: StorageQuotaRecord
    public let createdAt: Date
    public let expiresAt: Date
    /// Missing on legacy reservations. A live owner is retained even after the
    /// nominal timeout because its storage operation can still be in flight.
    public let ownerProcessID: Int32?
    /// A physical quarantine copy which this reservation will move into the
    /// active attachment namespace. Nil for ordinary and legacy reservations.
    public let replacedQuarantine: StorageQuotaRecord?
}

public struct StorageQuotaUsage: Codable, Equatable, Sendable {
    public let committedBytes: Int64
    public let projectedBytes: Int64
    public let recordCount: Int
    public let reservationCount: Int
    public let ledgerGeneration: UInt64
}

/// Host-held proof that an authoritative scan began at a particular ledger
/// generation and directory identity. It is not a reservation or write grant.
public struct StorageQuotaScanFence: Equatable, Sendable {
    fileprivate let device: dev_t
    fileprivate let inode: ino_t
    fileprivate let generation: UInt64
    fileprivate let abandonedReservations: Set<UUID>
}

public enum StorageQuotaError: Error, Equatable, Sendable {
    case invalidRecord
    case recordTooLarge(limit: Int64, requested: Int64)
    case totalExceeded(limit: Int64, projected: Int64)
    case staleGeneration(current: UInt64, proposed: UInt64)
    case contentSizeConflict(String)
    case reservationConflict
    case missingReservation(UUID)
    case expiredReservation(UUID)
    case generationExhausted
    case corruptLedger
    case unsafeRoot
    case coordinationBusy
    case staleReconciliation
    case pendingReservations
}

public enum StorageQuotaFaultPoint: String, Sendable {
    case afterTemporaryWriteBeforeRename
    case afterReservationPersist
    case afterCommitPersist
    case afterReleasePersist
    case afterReconcilePersist
}

public struct StorageQuotaConfiguration: Sendable {
    public var perRecordBytes: Int64
    /// Nil keeps the same limit for every scope; live app storage can allow
    /// bounded attachment blobs without increasing the limit for JSON state.
    public var perBlobBytes: Int64?
    public var totalBytes: Int64
    public var reservationLifetime: TimeInterval

    public init(perRecordBytes: Int64 = 8 * 1_024 * 1_024, totalBytes: Int64 = 256 * 1_024 * 1_024,
                reservationLifetime: TimeInterval = 15 * 60, perBlobBytes: Int64? = nil) {
        self.perRecordBytes = perRecordBytes
        self.perBlobBytes = perBlobBytes
        self.totalBytes = totalBytes
        self.reservationLifetime = max(0, reservationLifetime)
    }
}

/// Durable app-wide quota authority. Reservations are persisted before bytes
/// are written; commits are token-idempotent and generation-checked.
public actor StorageQuotaLedger {
    public typealias Clock = @Sendable () -> Date
    public typealias FaultInjector = @Sendable (StorageQuotaFaultPoint) throws -> Void

    // Coordinating with another process can block until the file lock is
    // released. Preserve actor ordering without blocking cooperative workers.
    private nonisolated let ledgerExecutor = DispatchSerialQueue(label: "Filicon.StorageQuotaLedger")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { ledgerExecutor.asUnownedSerialExecutor() }

    private struct Completed: Codable, Sendable {
        let record: StorageQuotaRecord
        let completedAt: Date
    }
    private struct State: Codable, Sendable {
        var version = 1
        var ledgerGeneration: UInt64 = 0
        var records: [String: StorageQuotaRecord] = [:]
        var reservations: [UUID: StorageQuotaReservation] = [:]
        var completed: [UUID: Completed] = [:]
    }

    private let rootURL: URL
    private let ledgerURL: URL
    private let configuration: StorageQuotaConfiguration
    private let clock: Clock
    private let injectFault: FaultInjector
    private var state: State

    public init(
        rootURL: URL,
        configuration: StorageQuotaConfiguration = .init(),
        clock: @escaping Clock = Date.init,
        faultInjector: @escaping FaultInjector = { _ in }
    ) throws {
        guard configuration.perRecordBytes >= 0, (configuration.perBlobBytes ?? 0) >= 0, configuration.totalBytes >= 0,
              configuration.reservationLifetime.isFinite else { throw StorageQuotaError.invalidRecord }
        self.rootURL = rootURL
        ledgerURL = rootURL.appending(path: "storage-quota-v1.json")
        self.configuration = configuration
        self.clock = clock
        self.injectFault = faultInjector
        let loaded = try Self.withDirectoryLock(rootURL) {
            try Self.load(rootURL: rootURL, ledgerURL: rootURL.appending(path: "storage-quota-v1.json"))
        }
        try Self.validateLoaded(loaded, configuration: configuration)
        state = loaded
    }

    private static func validateLoaded(_ loaded: State, configuration: StorageQuotaConfiguration) throws {
        guard loaded.records.allSatisfy({ $0.key == $0.value.recordID && Self.isValid($0.value, configuration: configuration) }),
              loaded.reservations.allSatisfy({ $0.key == $0.value.id && Self.isValid($0.value.record, configuration: configuration)
                  && ($0.value.ownerProcessID == nil || ($0.value.ownerProcessID ?? 0) > 0) }),
              loaded.completed.allSatisfy({ Self.isValid($0.value.record, configuration: configuration) }) else {
            throw StorageQuotaError.corruptLedger
        }
        let reservationRecordIDs = loaded.reservations.values.map(\.record.recordID)
        guard Set(reservationRecordIDs).count == reservationRecordIDs.count else { throw StorageQuotaError.corruptLedger }
        let sources = loaded.reservations.values.compactMap(\.replacedQuarantine)
        guard Set(sources.map(\.recordID)).count == sources.count else { throw StorageQuotaError.corruptLedger }
        var projected = loaded.records
        for reservation in loaded.reservations.values {
            guard reservation.record.generation > (loaded.records[reservation.record.recordID]?.generation ?? 0) else {
                throw StorageQuotaError.corruptLedger
            }
            if let source = reservation.replacedQuarantine {
                guard Self.validQuarantineTransfer(source: source, target: reservation.record),
                      loaded.records[source.recordID] == source,
                      loaded.records[reservation.record.recordID] == nil,
                      !reservationRecordIDs.contains(source.recordID) else { throw StorageQuotaError.corruptLedger }
                projected.removeValue(forKey: source.recordID)
            }
            projected[reservation.record.recordID] = reservation.record
        }
        guard Self.hasConsistentContentSizes(Array(projected.values)) else { throw StorageQuotaError.corruptLedger }
        guard Self.chargedBytes(Array(projected.values)) <= configuration.totalBytes else { throw StorageQuotaError.corruptLedger }
    }

    /// AppModel integration point after startup data-root settlement.
    public static func live(
        dataRoot: URL,
        configuration: StorageQuotaConfiguration = .init(perBlobBytes: AttachmentLimits.videoBytes),
        clock: @escaping Clock = Date.init,
        faultInjector: @escaping FaultInjector = { _ in }
    ) throws -> StorageQuotaLedger {
        try .init(rootURL: dataRoot.appending(path: "quota", directoryHint: .isDirectory), configuration: configuration, clock: clock, faultInjector: faultInjector)
    }

    public func reserve(_ record: StorageQuotaRecord, token: UUID = UUID(),
                        reusingQuarantinedAttachment: Bool = false) throws -> StorageQuotaReservation {
        try withCoordinatedState { try reserveLocked(record, token: token, reusingQuarantinedAttachment: reusingQuarantinedAttachment) }
    }

    private func reserveLocked(_ record: StorageQuotaRecord, token: UUID,
                               reusingQuarantinedAttachment: Bool) throws -> StorageQuotaReservation {
        try validate(record)
        if let existing = state.reservations[token] {
            guard existing.record == record else { throw StorageQuotaError.reservationConflict }
            return existing
        }
        if let completed = state.completed[token] {
            guard completed.record == record else { throw StorageQuotaError.reservationConflict }
            return .init(id: token, record: record, createdAt: completed.completedAt,
                expiresAt: completed.completedAt, ownerProcessID: nil, replacedQuarantine: nil)
        }
        if state.reservations.values.contains(where: { $0.record.recordID == record.recordID || $0.replacedQuarantine?.recordID == record.recordID }) {
            throw StorageQuotaError.reservationConflict
        }
        if let contentID = record.contentID,
           (Array(state.records.values) + state.reservations.values.map(\.record)).contains(where: { $0.contentID == contentID && $0.byteCount != record.byteCount }) {
            throw StorageQuotaError.contentSizeConflict(contentID)
        }
        let current = state.records[record.recordID]?.generation ?? 0
        guard record.generation > current else { throw StorageQuotaError.staleGeneration(current: current, proposed: record.generation) }
        let sourceID = "quarantined-attachment-blob\u{1f}\(record.key)"
        var source: StorageQuotaRecord?
        if reusingQuarantinedAttachment, current == 0, let candidate = state.records[sourceID],
           Self.validQuarantineTransfer(source: candidate, target: record) {
            guard !state.reservations.values.contains(where: { $0.record.recordID == sourceID || $0.replacedQuarantine?.recordID == sourceID }) else {
                throw StorageQuotaError.reservationConflict
            }
            source = candidate
        }
        let projected = projectedBytes(adding: record, replacing: source)
        guard projected <= configuration.totalBytes else { throw StorageQuotaError.totalExceeded(limit: configuration.totalBytes, projected: projected) }
        let now = clock()
        let reservation = StorageQuotaReservation(id: token, record: record, createdAt: now,
            expiresAt: now.addingTimeInterval(configuration.reservationLifetime), ownerProcessID: getpid(), replacedQuarantine: source)
        let previous = state
        state.reservations[token] = reservation
        try persist(revertingTo: previous)
        try injectFault(.afterReservationPersist)
        return reservation
    }

    @discardableResult
    public func commit(_ reservationID: UUID) throws -> StorageQuotaRecord {
        try withCoordinatedState { try commitLocked(reservationID) }
    }

    private func commitLocked(_ reservationID: UUID) throws -> StorageQuotaRecord {
        if let completed = state.completed[reservationID] { return completed.record }
        guard let reservation = state.reservations[reservationID] else { throw StorageQuotaError.missingReservation(reservationID) }
        guard reservation.expiresAt > clock() || reservation.ownerProcessID == getpid() else {
            throw StorageQuotaError.expiredReservation(reservationID)
        }
        let current = state.records[reservation.record.recordID]?.generation ?? 0
        guard reservation.record.generation > current else {
            throw StorageQuotaError.staleGeneration(current: current, proposed: reservation.record.generation)
        }
        let previous = state
        if let source = reservation.replacedQuarantine {
            guard state.records[source.recordID] == source else { throw StorageQuotaError.reservationConflict }
            state.records.removeValue(forKey: source.recordID)
        }
        state.records[reservation.record.recordID] = reservation.record
        state.reservations.removeValue(forKey: reservationID)
        state.completed[reservationID] = .init(record: reservation.record, completedAt: clock())
        trimCompleted()
        try persist(revertingTo: previous)
        try injectFault(.afterCommitPersist)
        return reservation.record
    }

    public func release(_ reservationID: UUID) throws {
        try withCoordinatedState { try releaseLocked(reservationID) }
    }

    private func releaseLocked(_ reservationID: UUID) throws {
        guard state.reservations[reservationID] != nil else { return }
        let previous = state
        state.reservations.removeValue(forKey: reservationID)
        try persist(revertingTo: previous)
        try injectFault(.afterReleasePersist)
    }

    /// Removes a committed logical record. CAS bytes remain charged while any
    /// other logical record references the same content id.
    public func remove(scope: String, key: String, expectedGeneration: UInt64? = nil) throws {
        try withCoordinatedState { try removeLocked(scope: scope, key: key, expectedGeneration: expectedGeneration) }
    }

    private func removeLocked(scope: String, key: String, expectedGeneration: UInt64?) throws {
        let id = "\(scope)\u{1f}\(key)"
        guard !state.reservations.values.contains(where: { $0.record.recordID == id || $0.replacedQuarantine?.recordID == id }) else {
            throw StorageQuotaError.reservationConflict
        }
        guard let current = state.records[id] else { return }
        if let expectedGeneration, current.generation != expectedGeneration {
            throw StorageQuotaError.staleGeneration(current: current.generation, proposed: expectedGeneration)
        }
        let previous = state
        state.records.removeValue(forKey: id)
        try persist(revertingTo: previous)
    }

    /// A local snapshot; use `currentUsage()` where a cross-process refresh is required.
    public func usage() -> StorageQuotaUsage {
        .init(
            committedBytes: Self.chargedBytes(Array(state.records.values)),
            projectedBytes: projectedBytes(adding: nil),
            recordCount: state.records.count,
            reservationCount: state.reservations.count,
            ledgerGeneration: state.ledgerGeneration
        )
    }

    /// A local snapshot; use `currentRecord` before making a cross-process decision.
    public func record(scope: String, key: String) -> StorageQuotaRecord? { state.records["\(scope)\u{1f}\(key)"] }

    public func currentUsage() throws -> StorageQuotaUsage {
        try withCoordinatedState { usage() }
    }

    public func currentRecord(scope: String, key: String) throws -> StorageQuotaRecord? {
        try withCoordinatedState { record(scope: scope, key: key) }
    }

    /// Capture before scanning the app stores. A live reservation means a
    /// write may already be between its quota and storage commits, so its
    /// snapshot cannot safely replace the ledger's committed records.
    public func beginReconciliationScan(now: Date? = nil) throws -> StorageQuotaScanFence {
        try withCoordinatedState {
            let instant = now ?? clock()
            guard !state.reservations.values.contains(where: { Self.shouldRetain($0, at: instant) }) else {
                throw StorageQuotaError.pendingReservations
            }
            var info = stat()
            guard lstat(rootURL.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw StorageQuotaError.unsafeRoot
            }
            // Keep abandoned writes charged until their actual storage is
            // observed and the replacement ledger is committed atomically.
            return .init(device: info.st_dev, inode: info.st_ino, generation: state.ledgerGeneration,
                         abandonedReservations: Set(state.reservations.keys))
        }
    }

    /// Replays startup against an authoritative scan of actual stores and
    /// expires abandoned reservations. Passing nil preserves committed rows.
    @discardableResult
    public func reconcile(authoritativeRecords: [StorageQuotaRecord]? = nil, fence: StorageQuotaScanFence? = nil,
                          now: Date? = nil) throws -> StorageQuotaUsage {
        try withCoordinatedState {
            if authoritativeRecords != nil {
                var info = stat()
                guard let fence, lstat(rootURL.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                      fence.device == info.st_dev, fence.inode == info.st_ino,
                      fence.generation == state.ledgerGeneration else { throw StorageQuotaError.staleReconciliation }
                guard Set(state.reservations.keys) == fence.abandonedReservations else { throw StorageQuotaError.staleReconciliation }
            }
            return try reconcileLocked(authoritativeRecords: authoritativeRecords)
        }
    }

    private func reconcileLocked(authoritativeRecords: [StorageQuotaRecord]?) throws -> StorageQuotaUsage {
        var reconciledRecords = state.records
        if let authoritativeRecords {
            var replacement: [String: StorageQuotaRecord] = [:]
            for record in authoritativeRecords {
                try validate(record)
                if let prior = replacement[record.recordID] {
                    if prior.generation == record.generation, prior != record { throw StorageQuotaError.corruptLedger }
                    if prior.generation > record.generation { continue }
                }
                replacement[record.recordID] = record
            }
            // Scans reconstruct sizes, often with generation 1. Preserve both
            // committed and abandoned reservation high-water marks so a stale
            // writer cannot become current after the scan retires the token.
            let pendingGenerations = Dictionary(uniqueKeysWithValues: state.reservations.values.map {
                ($0.record.recordID, $0.record.generation)
            })
            for id in Array(replacement.keys) {
                guard let scanned = replacement[id] else { continue }
                let highWater = max(state.records[id]?.generation ?? 0, pendingGenerations[id] ?? 0)
                guard highWater > scanned.generation else { continue }
                replacement[id] = .init(scope: scanned.scope, key: scanned.key, byteCount: scanned.byteCount,
                    contentID: scanned.contentID, generation: highWater)
            }
            guard Self.chargedBytes(Array(replacement.values)) <= configuration.totalBytes else {
                throw StorageQuotaError.totalExceeded(limit: configuration.totalBytes, projected: Self.chargedBytes(Array(replacement.values)))
            }
            guard Self.hasConsistentContentSizes(Array(replacement.values)) else { throw StorageQuotaError.corruptLedger }
            reconciledRecords = replacement
        }
        // A non-authoritative maintenance call must not release bytes that a
        // crashed writer may have installed. An authoritative scan has already
        // fenced every abandoned reservation and can retire them atomically.
        let reconciledReservations = authoritativeRecords == nil ? state.reservations : [:]
        var projectedRecords = reconciledRecords
        for reservation in reconciledReservations.values {
            if let source = reservation.replacedQuarantine { projectedRecords.removeValue(forKey: source.recordID) }
            projectedRecords[reservation.record.recordID] = reservation.record
        }
        let projected = Self.chargedBytes(Array(projectedRecords.values))
        guard projected <= configuration.totalBytes else {
            throw StorageQuotaError.totalExceeded(limit: configuration.totalBytes, projected: projected)
        }
        let previous = state
        state.records = reconciledRecords
        state.reservations = reconciledReservations
        trimCompleted()
        try persist(revertingTo: previous)
        try injectFault(.afterReconcilePersist)
        return usage()
    }

    private func validate(_ record: StorageQuotaRecord) throws {
        let limit = Self.recordLimit(for: record.scope, configuration: configuration)
        guard Self.isValid(record, configuration: configuration) else {
            if record.byteCount > limit {
                throw StorageQuotaError.recordTooLarge(limit: limit, requested: record.byteCount)
            }
            throw StorageQuotaError.invalidRecord
        }
    }

    private static func recordLimit(for scope: String, configuration: StorageQuotaConfiguration) -> Int64 {
        switch scope {
        case "attachment-blob", "quarantined-attachment-blob", "channel-attachment-blob",
             "channel-quarantined-attachment-blob", "agent-image-blob", "quarantined-agent-image-blob", "avatar-blob":
            return configuration.perBlobBytes ?? configuration.perRecordBytes
        default:
            return configuration.perRecordBytes
        }
    }

    private static func isValid(_ record: StorageQuotaRecord, configuration: StorageQuotaConfiguration) -> Bool {
        !record.scope.isEmpty && !record.key.isEmpty && record.scope.utf8.count <= 128 && record.key.utf8.count <= 512
            && !record.scope.contains("\u{1f}") && !record.key.contains("\u{1f}") && record.generation > 0 && record.byteCount >= 0
            && record.byteCount <= recordLimit(for: record.scope, configuration: configuration) && (record.contentID?.utf8.count ?? 0) <= 512
            && (record.contentID == nil || record.contentID?.isEmpty == false)
    }

    private static func validQuarantineTransfer(source: StorageQuotaRecord, target: StorageQuotaRecord) -> Bool {
        source.scope == "quarantined-attachment-blob" && target.scope == "attachment-blob"
            && source.key == target.key && source.key.utf8.count == 64
            && source.key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && source.byteCount == target.byteCount && source.contentID == nil && target.contentID == nil
    }

    private func projectedBytes(adding record: StorageQuotaRecord?, replacing source: StorageQuotaRecord? = nil) -> Int64 {
        let reservations = state.reservations.values.filter { $0.record.recordID != record?.recordID }
        var transferred = Set(reservations.compactMap { $0.replacedQuarantine?.recordID })
        if let source { transferred.insert(source.recordID) }
        var records = state.records.values.filter { !transferred.contains($0.recordID) }
        records.append(contentsOf: reservations.map(\.record))
        if let record { records.append(record) }
        // The old committed bytes can remain on disk until a replacement
        // commits. Charge the larger value for a shared logical record, and
        // both values when they represent distinct content identities.
        return Self.chargedBytes(records)
    }

    private static func chargedBytes(_ records: [StorageQuotaRecord]) -> Int64 {
        var charges: [String: Int64] = [:]
        for record in records { charges[record.chargeID] = max(charges[record.chargeID] ?? 0, record.byteCount) }
        var result: Int64 = 0
        for value in charges.values {
            let (sum, overflow) = result.addingReportingOverflow(value)
            if overflow { return .max }
            result = sum
        }
        return result
    }

    private static func hasConsistentContentSizes(_ records: [StorageQuotaRecord]) -> Bool {
        var sizes: [String: Int64] = [:]
        for record in records {
            guard let contentID = record.contentID else { continue }
            if let size = sizes[contentID], size != record.byteCount { return false }
            sizes[contentID] = record.byteCount
        }
        return true
    }

    private static func shouldRetain(_ reservation: StorageQuotaReservation, at instant: Date) -> Bool {
        if reservation.expiresAt > instant { return true }
        // Legacy records have no owner identity and retain their previous TTL
        // behavior. For new records, PID reuse and permission errors are
        // intentionally conservative: they can delay cleanup, not remove a
        // live process's quota reservation.
        guard let pid = reservation.ownerProcessID, pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func trimCompleted() {
        guard state.completed.count > 1_024 else { return }
        let remove = state.completed.sorted {
            $0.value.completedAt == $1.value.completedAt
                ? $0.key.uuidString < $1.key.uuidString
                : $0.value.completedAt < $1.value.completedAt
        }.prefix(state.completed.count - 1_024)
        for item in remove { state.completed.removeValue(forKey: item.key) }
    }

    /// Every cooperating ledger instance refreshes and mutates under the same
    /// persistent lock. Never unlink the lock file while a process may hold it.
    private func withCoordinatedState<T>(_ operation: () throws -> T) throws -> T {
        try Self.withDirectoryLock(rootURL) {
            let loaded = try Self.load(rootURL: rootURL, ledgerURL: ledgerURL)
            try Self.validateLoaded(loaded, configuration: configuration)
            state = loaded
            return try operation()
        }
    }

    private static func withDirectoryLock<T>(_ root: URL, _ operation: () throws -> T) throws -> T {
        try ensureSafeRoot(root)
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw StorageQuotaError.unsafeRoot }
        defer { close(directory) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        var descriptor: Int32 = -1
        while descriptor < 0 {
            descriptor = openat(directory, ".storage-quota.lock",
                O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
            if descriptor >= 0 { break }
            let code = errno
            guard code == ENOENT || code == EINTR else { throw StorageQuotaError.unsafeRoot }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw StorageQuotaError.unsafeRoot }
            usleep(1_000)
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
            throw StorageQuotaError.unsafeRoot
        }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw StorageQuotaError.unsafeRoot }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw StorageQuotaError.coordinationBusy }
            usleep(10_000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    /// An error before the atomic rename must not create an in-memory receipt
    /// for state that was never committed to disk. Post-persist fault points
    /// run only after this returns and intentionally retain the durable state.
    private func persist(revertingTo previous: State) throws {
        do { try persist() }
        catch { state = previous; throw error }
    }

    private func persist() throws {
        guard state.ledgerGeneration < .max else { throw StorageQuotaError.corruptLedger }
        state.ledgerGeneration += 1
        let data = try JSONEncoder.stable.encode(state)
        try Self.ensureSafeRoot(rootURL)
        let temporary = rootURL.appending(path: ".storage-quota-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw StorageQuotaError.corruptLedger
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let descriptor = open(temporary.path, O_RDONLY)
        guard descriptor >= 0 else { throw StorageQuotaError.corruptLedger }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0, chmod(temporary.path, 0o600) == 0 else { throw StorageQuotaError.corruptLedger }
        try injectFault(.afterTemporaryWriteBeforeRename)
        guard Darwin.rename(temporary.path, ledgerURL.path) == 0 else { throw StorageQuotaError.corruptLedger }
        let directoryDescriptor = open(rootURL.path, O_RDONLY)
        if directoryDescriptor >= 0 { _ = fsync(directoryDescriptor); close(directoryDescriptor) }
    }

    private static func load(rootURL: URL, ledgerURL: URL) throws -> State {
        try ensureSafeRoot(rootURL)
        for entry in (try? FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)) ?? []
        where entry.lastPathComponent.hasPrefix(".storage-quota-") && entry.pathExtension == "tmp" {
            try? FileManager.default.removeItem(at: entry)
        }
        // fileExists follows symlinks and reports a dangling link as absent;
        // that must not turn a damaged authority into a new empty ledger.
        let descriptor = open(ledgerURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if descriptor < 0 {
            if errno == ENOENT { return State() }
            throw StorageQuotaError.corruptLedger
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1, fchmod(descriptor, 0o600) == 0 else { throw StorageQuotaError.corruptLedger }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try? handle.readToEnd(), var loaded = try? decoder.decode(State.self, from: data), loaded.version == 1 else {
            throw StorageQuotaError.corruptLedger
        }
        loaded.completed = loaded.completed.filter { !$0.value.record.recordID.isEmpty }
        return loaded
    }

    private static func ensureSafeRoot(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { throw StorageQuotaError.unsafeRoot }
        guard chmod(root.path, 0o700) == 0 else { throw StorageQuotaError.unsafeRoot }
    }
}

private extension JSONEncoder {
    static var stable: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }
}
