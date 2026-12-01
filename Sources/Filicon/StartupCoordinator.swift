import AppKit
import Darwin
import FiliconAppServices
import Foundation

struct AppStartupContext: Sendable {
    let root: URL
    let settlement: StartupDataRootSettlement
    let warning: String?

    static func production(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleURL: URL = Bundle.main.bundleURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> AppStartupContext {
        #if FILICON_LIMITED_BETA
        let canonical = homeDirectory.appending(path: "Library/Application Support/Filicon Limited Beta", directoryHint: .isDirectory)
        let settlement = try StartupDataRootSettler.prepareCanonicalRoot(canonical)
        return .init(root: canonical, settlement: settlement, warning: nil)
        #else
        let canonical = homeDirectory.appending(path: "Library/Application Support/Filicon", directoryHint: .isDirectory)
        if let raw = environment["FILICON_DATA_ROOT"] {
            let root = try validatedOverride(raw)
            return .init(root: root, settlement: .init(route: .unchanged, reason: .dataRootOverride, root: root), warning: nil)
        }
        // Packaged, swift run, and Xcode launches share the same data root.
        // Never discover or migrate another application's private directory.
        let settlement = try StartupDataRootSettler.prepareCanonicalRoot(canonical)
        return .init(root: canonical, settlement: settlement, warning: nil)
        #endif
    }

    static func isolated(root: URL, reason: StartupDataRootReason = .lab) throws -> AppStartupContext {
        let value = try validatedExplicitRoot(root)
        return .init(root: value, settlement: .init(route: .unchanged, reason: reason, root: value), warning: nil)
    }

    private static func validatedOverride(_ raw: String) throws -> URL {
        guard !raw.contains("\0"), !raw.contains("\n"), !raw.contains("\r"), !raw.contains("://") else { throw StartupContextError.unsafeOverride }
        let url = URL(fileURLWithPath: raw, isDirectory: true)
        guard raw.hasPrefix("/"), url.path == raw || url.path + "/" == raw else { throw StartupContextError.unsafeOverride }
        return try validatedExplicitRoot(url)
    }

    private static func validatedExplicitRoot(_ raw: URL) throws -> URL {
        let path = raw.path
        guard raw.isFileURL, path.hasPrefix("/"), !path.contains("//"),
              !raw.pathComponents.contains(where: { $0 == "." || $0 == ".." }) else { throw StartupContextError.unsafeOverride }
        // Preserve the supplied spelling: standardization may rewrite /private/tmp
        // to /tmp, which is itself a symbolic link on macOS.
        let root = URL(fileURLWithPath: path, isDirectory: true)
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in root.pathComponents.dropFirst() {
            current.append(path: component)
            var info = stat()
            if lstat(current.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK { throw StartupContextError.unsafeOverride }
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        return root
    }
}

enum StartupContextError: LocalizedError {
    case unsafeOverride
    var errorDescription: String? { "The override must be an absolute, non-symlink local directory without traversal components." }
}

enum WorkspaceRootConnectionPhase: String, Sendable { case loading, connected, reconnecting, unreachable }

struct WorkspaceRootConnection: Equatable, Sendable {
    var phase: WorkspaceRootConnectionPhase = .loading
    var failureCount = 0
    var message: String?
}

struct WorkspaceRootTicket: Equatable, Sendable {
    let rootGeneration: UInt64
    let accountGeneration: UInt64
}

/// Single-flight, generation-fenced retry state used by AppModel. A request
/// arriving while disconnected is retained exactly once for the next success.
@MainActor
final class WorkspaceRootResilience {
    private(set) var connection = WorkspaceRootConnection()
    private(set) var generation: UInt64 = 1
    private(set) var accountGeneration: UInt64 = 1
    private(set) var hasQueuedReload = false
    private var retryTask: Task<Void, Never>?

    func begin(accountGeneration: UInt64? = nil) -> WorkspaceRootTicket {
        if let accountGeneration, accountGeneration != self.accountGeneration {
            self.accountGeneration = accountGeneration
            invalidate()
        }
        connection.phase = connection.phase == .connected ? .reconnecting : .loading
        return .init(rootGeneration: generation, accountGeneration: self.accountGeneration)
    }

    func fail(_ error: Error, ticket: WorkspaceRootTicket) {
        guard accepts(ticket) else { return }
        connection.failureCount += 1
        connection.phase = connection.phase == .reconnecting ? .reconnecting : .unreachable
        connection.message = String(error.localizedDescription.prefix(1_000))
    }

    func succeed(ticket: WorkspaceRootTicket) -> Bool {
        guard accepts(ticket) else { return false }
        connection = .init(phase: .connected)
        let queued = hasQueuedReload
        hasQueuedReload = false
        return queued
    }

    func invalidate() { generation &+= 1; retryTask?.cancel(); retryTask = nil }
    func updateAccountGeneration(_ value: UInt64) {
        guard value != accountGeneration else { return }
        accountGeneration = value
        invalidate()
    }
    func queueReload() { hasQueuedReload = true }

    func retry(_ operation: @escaping @MainActor @Sendable (WorkspaceRootTicket) async -> Void) {
        guard retryTask == nil else { return }
        let ticket = begin()
        retryTask = Task { [weak self] in
            await operation(ticket)
            self?.retryTask = nil
        }
    }

    private func accepts(_ ticket: WorkspaceRootTicket) -> Bool {
        ticket.rootGeneration == generation && ticket.accountGeneration == accountGeneration
    }
}

struct AppQuotaBatchEntry: Sendable {
    let scope: String
    let key: String
    let byteCount: Int64
    var identity: String { scope + "\u{1f}" + key }
}

actor AppQuotaWriter {
    private let ledger: StorageQuotaLedger
    private let retryTick: @Sendable () async throws -> Void
    private var generations: [String: UInt64] = [:]
    private var operationsAwaitingQuota: Set<UUID> = []
    private var operationsAwaitingRelease: Set<UUID> = []
    private var pendingCommitRetryTask: Task<Void, Never>?
    private var pendingCommitRetryID: UUID?
    private struct WriteWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var activeWrites: Set<String> = []
    private var writeWaiters: [String: [WriteWaiter]] = [:]

    init(ledger: StorageQuotaLedger,
         retryTick: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(5)) }) {
        self.ledger = ledger
        self.retryTick = retryTick
    }

    func beginReconciliationScan() async throws -> StorageQuotaScanFence {
        // Settle known or potentially written bytes before scanning if storage
        // is now writable; never discard a live reservation as stale data.
        try await settleCompletedOperations()
        return try await ledger.beginReconciliationScan()
    }

    private func settleCompletedOperations() async throws {
        for token in operationsAwaitingQuota {
            do { _ = try await ledger.commit(token); operationsAwaitingQuota.remove(token) }
            catch StorageQuotaError.expiredReservation { operationsAwaitingQuota.remove(token) }
            catch StorageQuotaError.missingReservation { operationsAwaitingQuota.remove(token) }
            catch { throw error }
        }
        for token in operationsAwaitingRelease {
            try await ledger.release(token)
            operationsAwaitingRelease.remove(token)
        }
        if operationsAwaitingQuota.isEmpty && operationsAwaitingRelease.isEmpty {
            pendingCommitRetryTask?.cancel()
            pendingCommitRetryTask = nil
            pendingCommitRetryID = nil
        }
    }

    private func schedulePendingCommitRetry() {
        guard pendingCommitRetryTask == nil, !operationsAwaitingQuota.isEmpty || !operationsAwaitingRelease.isEmpty else { return }
        let id = UUID(), tick = retryTick
        pendingCommitRetryID = id
        pendingCommitRetryTask = Task { [weak self] in
            do { try await tick() }
            catch { await self?.retirePendingCommitRetry(id); return }
            guard !Task.isCancelled else { return }
            await self?.retryCompletedOperations(id)
        }
    }

    private func retirePendingCommitRetry(_ id: UUID) {
        guard pendingCommitRetryID == id else { return }
        pendingCommitRetryID = nil
        pendingCommitRetryTask = nil
    }

    private func retryCompletedOperations(_ id: UUID) async {
        guard pendingCommitRetryID == id else { return }
        pendingCommitRetryID = nil
        pendingCommitRetryTask = nil
        do { try await settleCompletedOperations() }
        catch { schedulePendingCommitRetry() }
    }

    func reconcile(_ records: [StorageQuotaRecord], fence: StorageQuotaScanFence? = nil) async throws -> StorageQuotaUsage {
        let effectiveFence: StorageQuotaScanFence
        if let fence { effectiveFence = fence }
        else { effectiveFence = try await beginReconciliationScan() }
        let usage = try await ledger.reconcile(authoritativeRecords: records, fence: effectiveFence)
        for record in records {
            let identity = record.scope + "\u{1f}" + record.key
            generations[identity] = max(generations[identity] ?? 0, record.generation)
        }
        return usage
    }

    private func acquireWrite(_ identity: String) async throws {
        try Task.checkCancellation()
        if activeWrites.insert(identity).inserted { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { writeWaiters[identity, default: []].append(.init(id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.cancelWriteWaiter(identity, id: id) }
        }
        if Task.isCancelled {
            releaseWrite(identity)
            throw CancellationError()
        }
    }

    private func cancelWriteWaiter(_ identity: String, id: UUID) {
        guard var queue = writeWaiters[identity], let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        if queue.isEmpty { writeWaiters.removeValue(forKey: identity) } else { writeWaiters[identity] = queue }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseWrite(_ identity: String) {
        guard var queue = writeWaiters[identity], !queue.isEmpty else { activeWrites.remove(identity); return }
        let next = queue.removeFirst()
        if queue.isEmpty { writeWaiters.removeValue(forKey: identity) } else { writeWaiters[identity] = queue }
        next.continuation.resume()
    }

    /// Reserve every record before starting a multi-file operation. Ordered
    /// per-record locks avoid local deadlocks; the ledger excludes concurrent
    /// reservations from other processes. Partial storage failures are charged
    /// conservatively until the next authoritative scan.
    func performBatch<T: Sendable>(entries: [AppQuotaBatchEntry],
                                   operation: @Sendable () async throws -> T) async throws -> T {
        let ordered = entries.sorted { $0.identity < $1.identity }
        guard Set(ordered.map(\.identity)).count == ordered.count else { throw StorageQuotaError.invalidRecord }
        var acquired: [String] = []
        defer { for identity in acquired.reversed() { releaseWrite(identity) } }
        for entry in ordered {
            try await acquireWrite(entry.identity)
            acquired.append(entry.identity)
        }
        var attempted: [(entry: AppQuotaBatchEntry, token: UUID, generation: UInt64)] = []
        var operationStarted = false
        do {
            for entry in ordered {
                try Task.checkCancellation()
                let durable = try await ledger.currentRecord(scope: entry.scope, key: entry.key)?.generation ?? 0
                let current = max(generations[entry.identity] ?? 0, durable)
                guard current < UInt64.max else { throw StorageQuotaError.generationExhausted }
                let generation = current + 1, token = UUID()
                // Reserve may throw after persisting; retain the token before
                // the call so cleanup can release that exact reservation.
                attempted.append((entry, token, generation))
                _ = try await ledger.reserve(.init(scope: entry.scope, key: entry.key,
                    byteCount: entry.byteCount, generation: generation), token: token)
            }
            try Task.checkCancellation()
            operationStarted = true
            let result = try await operation()
            for item in attempted {
                _ = try await ledger.commit(item.token)
                generations[item.entry.identity] = item.generation
            }
            return result
        } catch {
            for item in attempted {
                if operationStarted {
                    do { _ = try await ledger.commit(item.token) }
                    catch {
                        operationsAwaitingQuota.insert(item.token)
                        schedulePendingCommitRetry()
                    }
                } else {
                    do { try await ledger.release(item.token) }
                    catch { operationsAwaitingRelease.insert(item.token); schedulePendingCommitRetry() }
                }
                if let record = try? await ledger.currentRecord(scope: item.entry.scope, key: item.entry.key) {
                    generations[item.entry.identity] = max(generations[item.entry.identity] ?? 0, record.generation)
                }
            }
            throw error
        }
    }

    func perform<T: Sendable>(scope: String, key: String, data: Data,
                              accountForPartialFailure: Bool = false,
                              reusingQuarantinedAttachment: Bool = false,
                              returnAfterRecoveredCommit: Bool = false,
                              operation: @Sendable () async throws -> T) async throws -> T {
        let identity = scope + "\u{1f}" + key
        try await acquireWrite(identity)
        defer { releaseWrite(identity) }
        try Task.checkCancellation()
        // A write or reconciliation can become durable before its caller sees
        // an error. Refresh even when a cached generation exists.
        let durable = try await ledger.currentRecord(scope: scope, key: key)?.generation ?? 0
        let current = max(generations[identity] ?? 0, durable)
        guard current < UInt64.max else { throw StorageQuotaError.generationExhausted }
        let generation = current + 1
        // Own the token before reserve: a durable reservation may exist even
        // when reserve throws after its write. Release only our own attempt.
        let token = UUID()
        var operationReturned = false
        var operationStarted = false
        var completedValue: T?
        do {
            let reservation = try await ledger.reserve(.init(scope: scope, key: key, byteCount: Int64(data.count), generation: generation),
                token: token, reusingQuarantinedAttachment: reusingQuarantinedAttachment)
            operationStarted = true
            let value = try await operation()
            completedValue = value
            operationReturned = true
            _ = try await ledger.commit(reservation.id)
            generations[identity] = generation
            return value
        } catch {
            var commitRecovered = false
            if operationReturned || (operationStarted && accountForPartialFailure) {
                // A completed or partially failed operation may have installed
                // bytes. Charge conservatively until an authoritative scan can
                // verify storage, retaining the reservation if commit fails.
                do { _ = try await ledger.commit(token); commitRecovered = true }
                catch {
                    operationsAwaitingQuota.insert(token)
                    schedulePendingCommitRetry()
                }
            } else {
                do { try await ledger.release(token) }
                catch { operationsAwaitingRelease.insert(token); schedulePendingCommitRetry() }
            }
            // Commit can also persist before reporting an error. Never retry
            // using a cached generation older than the ledger's actual record.
            if let record = try? await ledger.currentRecord(scope: scope, key: key) {
                generations[identity] = max(generations[identity] ?? 0, record.generation)
            }
            if returnAfterRecoveredCommit, operationReturned, commitRecovered, let completedValue {
                generations[identity] = max(generations[identity] ?? 0, generation)
                return completedValue
            }
            throw error
        }
    }
}
