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
        let canonical = homeDirectory.appending(path: "Library/Application Support/Filicon", directoryHint: .isDirectory)
        var warning: String?
        if let raw = environment["FILICON_DATA_ROOT"], !raw.isEmpty {
            do {
                let root = try validatedOverride(raw)
                return .init(root: root, settlement: .init(route: .unchanged, reason: .dataRootOverride, root: root), warning: nil)
            } catch {
                warning = "FILICON_DATA_ROOT was ignored because it is not a safe absolute directory: \(String(error.localizedDescription.prefix(500)))"
            }
        }
        // Packaged, swift run, and Xcode launches share the same data root.
        // Never discover or migrate another application's private directory.
        let settlement = try StartupDataRootSettler.prepareCanonicalRoot(canonical)
        return .init(root: canonical, settlement: settlement, warning: warning)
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
        guard raw.isFileURL, raw.path.hasPrefix("/"), raw.pathComponents.contains("..") == false else { throw StartupContextError.unsafeOverride }
        let root = raw.standardizedFileURL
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
    private var retryTask: (id: UUID, task: Task<Void, Never>)?
    var isRetrying: Bool { retryTask != nil }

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

    func invalidate() { generation &+= 1; retryTask?.task.cancel(); retryTask = nil }
    func updateAccountGeneration(_ value: UInt64) {
        guard value != accountGeneration else { return }
        accountGeneration = value
        invalidate()
    }
    func queueReload() { hasQueuedReload = true }

    @discardableResult
    func retry(_ operation: @escaping @MainActor @Sendable (WorkspaceRootTicket) async -> Void) -> Task<Void, Never> {
        if let retryTask { return retryTask.task }
        let ticket = begin()
        let id = UUID()
        let task = Task { [weak self] in
            await operation(ticket)
            guard self?.retryTask?.id == id else { return }
            self?.retryTask = nil
        }
        retryTask = (id, task)
        return task
    }

    private func accepts(_ ticket: WorkspaceRootTicket) -> Bool {
        ticket.rootGeneration == generation && ticket.accountGeneration == accountGeneration
    }
}

actor AppQuotaWriter {
    private let ledger: StorageQuotaLedger
    private var writeRevision: UInt64 = 0
    private var writeRevisions: [String: UInt64] = [:]
    private struct WaitingWrite {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var activeWrites: Set<String> = []
    private var waitingWrites: [String: [WaitingWrite]] = [:]
    private var retiredRecords: Set<String> = []
    private var restoredRetirements: Set<String> = []
    private var pendingReleases: [String: UUID] = [:]

    init(ledger: StorageQuotaLedger) { self.ledger = ledger }

    func restoreRetirements(conversationIDs: Set<UUID>) {
        let identities = Set(conversationIDs.map { "conversation\u{1f}" + $0.uuidString })
        restoredRetirements.formUnion(identities.subtracting(retiredRecords))
        retiredRecords.formUnion(identities)
    }

    func reconcile(_ records: [StorageQuotaRecord]) async throws -> StorageQuotaUsage {
        try await reconcile { records }
    }

    func reconcile(_ inventory: @Sendable () async throws -> [StorageQuotaRecord]) async throws -> StorageQuotaUsage {
        // Capture the fence before the first store read, then preserve both
        // active operations and operations that finish while the scan awaits.
        let revision = writeRevision, startingWrites = activeWrites
        let records = try await inventory()
        let changed = Set(writeRevisions.filter { $0.value > revision }.map(\.key))
        let protected = startingWrites.union(activeWrites).union(changed).union(retiredRecords)
        return try await ledger.reconcile(authoritativeRecords: records, preservingRecordIDs: protected, seedingRecordIDs: restoredRetirements)
    }

    func perform<T: Sendable>(scope: String, key: String, data: Data, operation: @Sendable () async throws -> T) async throws -> T {
        let identity = scope + "\u{1f}" + key
        guard !retiredRecords.contains(identity) else { throw CancellationError() }
        // Actor reentrancy permits another write while reserve/operation/commit
        // is suspended. Keep one reservation per record through its release;
        // otherwise a rename can reject the final turn's quota reservation.
        // A turn that is already cancelled still uses this writer to persist
        // native terminal cleanup. Keep its existing commit guards in charge.
        let allowsCancelledCleanup = Task.isCancelled
        try await acquireWrite(identity, allowsCancelledCleanup: allowsCancelledCleanup)
        noteWrite(identity)
        defer { noteWrite(identity); releaseWrite(identity) }
        guard !retiredRecords.contains(identity) else { throw CancellationError() }
        if !allowsCancelledCleanup { try Task.checkCancellation() }
        // Inventory may legitimately reset an untouched record's generation.
        try await releasePendingReservation(identity)
        if !allowsCancelledCleanup { try Task.checkCancellation() }
        // Read the authority after acquiring this record's write permit.
        let current = await ledger.record(scope: scope, key: key)?.generation ?? 0
        guard current < .max else { throw StorageQuotaError.generationExhausted }
        let generation = current + 1
        // Own the token before reserve: a durable reservation may exist even
        // when reserve throws after its write. Release only our own attempt.
        let token = UUID()
        do {
            let reservation = try await ledger.reserve(.init(scope: scope, key: key, byteCount: Int64(data.count), generation: generation), token: token)
            guard !retiredRecords.contains(identity) else { throw CancellationError() }
            if !allowsCancelledCleanup { try Task.checkCancellation() }
            let value = try await operation()
            _ = try await ledger.commit(reservation.id)
            return value
        } catch let operationError {
            do { try await ledger.release(token) }
            catch { pendingReleases[identity] = token }
            throw operationError
        }
    }

    func retire(scope: String, key: String, operation: @Sendable () async throws -> Void) async throws {
        let identity = scope + "\u{1f}" + key
        // Fence captured and future saves before waiting for the active write.
        // A retired conversation UUID stays closed for this writer's lifetime.
        retiredRecords.insert(identity)
        let allowsCancelledCleanup = Task.isCancelled
        try await acquireWrite(identity, allowsCancelledCleanup: allowsCancelledCleanup)
        noteWrite(identity)
        defer { noteWrite(identity); releaseWrite(identity) }
        if !allowsCancelledCleanup { try Task.checkCancellation() }
        // Keep the charge if storage deletion fails. A retry is idempotent.
        try await releasePendingReservation(identity)
        if !allowsCancelledCleanup { try Task.checkCancellation() }
        try await ledger.checkRemovalCapacity(scope: scope, key: key)
        if !allowsCancelledCleanup { try Task.checkCancellation() }
        try await operation()
        // Once storage deletion succeeds, even a later quota error must not
        // let a captured startup inventory seed this retired identity again.
        restoredRetirements.remove(identity)
        try await ledger.remove(scope: scope, key: key)
    }

    private func releasePendingReservation(_ identity: String) async throws {
        guard let token = pendingReleases[identity] else { return }
        // The same-record permit remains held while recovering only our token.
        // A post-persist error is safe to retry because release is idempotent.
        try await ledger.release(token)
        pendingReleases.removeValue(forKey: identity)
    }

    private func noteWrite(_ identity: String) {
        writeRevision &+= 1
        writeRevisions[identity] = writeRevision
    }

    private func acquireWrite(_ identity: String, allowsCancelledCleanup: Bool) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard allowsCancelledCleanup || !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                if activeWrites.insert(identity).inserted { continuation.resume(); return }
                waitingWrites[identity, default: []].append(.init(id: id, continuation: continuation))
            }
        } onCancel: {
            guard !allowsCancelledCleanup else { return }
            Task { await self.cancelWaitingWrite(identity, id: id) }
        }
    }

    private func releaseWrite(_ identity: String) {
        guard var waiting = waitingWrites[identity], !waiting.isEmpty else {
            activeWrites.remove(identity); return
        }
        let next = waiting.removeFirst()
        waitingWrites[identity] = waiting.isEmpty ? nil : waiting
        next.continuation.resume()
    }

    private func cancelWaitingWrite(_ identity: String, id: UUID) {
        guard var waiting = waitingWrites[identity], let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let cancelled = waiting.remove(at: index)
        waitingWrites[identity] = waiting.isEmpty ? nil : waiting
        cancelled.continuation.resume(throwing: CancellationError())
    }
}
