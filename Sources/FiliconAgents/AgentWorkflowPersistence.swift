import Foundation
import Darwin

enum AgentWorkflowSafePersistence {
    static func prepare(_ url: URL, fileManager: FileManager) throws {
        guard url.isFileURL, !url.lastPathComponent.isEmpty else {
            throw AgentWorkflowError.persistenceUnsafe
        }
        let parent = url.deletingLastPathComponent().standardizedFileURL
        try rejectSymbolicLinks(inExistingPath: parent, fileManager: fileManager)
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try rejectSymbolicLinks(inExistingPath: parent, fileManager: fileManager)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG else { throw AgentWorkflowError.persistenceUnsafe }
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else {
                throw AgentWorkflowError.persistenceUnsafe
            }
        } else if errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func withStoreLock<Value>(_ url: URL, fileManager: FileManager, _ operation: () throws -> Value) throws -> Value {
        try prepare(url, fileManager: fileManager)
        let directory = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        let deadline = DispatchTime.now().uptimeNanoseconds + 5_000_000_000
        var fd: Int32 = -1
        while fd < 0 {
            fd = openat(directory, ".\(url.lastPathComponent).lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            if fd >= 0 { break }
            let code = errno
            guard code == ENOENT || code == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            usleep(1_000)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw AgentWorkflowError.persistenceUnsafe
        }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try Task.checkCancellation()
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw POSIXError(.ETIMEDOUT) }
            usleep(10_000)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try operation()
    }

    static func read(_ url: URL, maximumBytes: Int, fileManager: FileManager) throws -> Data? {
        try prepare(url, fileManager: fileManager)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > maximumBytes {
            throw AgentWorkflowError.boundsExceeded("persistence file")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= maximumBytes else { throw AgentWorkflowError.boundsExceeded("persistence file") }
        return data
    }

    static func write(_ data: Data, to url: URL, fileManager: FileManager) throws {
        try prepare(url, fileManager: fileManager)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        try prepare(url, fileManager: fileManager)
    }

    private static func rejectSymbolicLinks(inExistingPath url: URL, fileManager: FileManager) throws {
        var current = url.standardizedFileURL
        var chain: [URL] = []
        while current.path != "/" {
            chain.append(current)
            let parent = current.deletingLastPathComponent()
            guard parent.path != current.path else { break }
            current = parent
        }
        for component in chain.reversed() where fileManager.fileExists(atPath: component.path) {
            let values = try component.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            // macOS exposes these fixed compatibility links into /private. Do not broadly trust
            // arbitrary top-level links: a caller may persist to another mounted/user-owned path.
            let trustedTopLevelCompatibilityLink = ["/etc", "/tmp", "/var"].contains(component.path)
            guard trustedTopLevelCompatibilityLink && values.isSymbolicLink == true
                    || values.isSymbolicLink != true && values.isDirectory == true else {
                throw AgentWorkflowError.persistenceUnsafe
            }
        }
    }
}

struct AgentWorkflowRunDocument: Codable, Sendable {
    static let schemaVersion = 8
    static let recoverySessionSchemaVersion = 7
    static let recoveryMetadataSchemaVersion = 6
    static let legacyCompatibleSchemaVersion = 5
    var schemaVersion: Int = Self.schemaVersion
    var runs: [AgentWorkflowRun]
    // Legacy documents have no owners; those running rows are recovered.
    var owners: [String: UUID]? = nil
    var generations: [String: UInt64]? = nil
    var schedules: [String: AgentWorkflowScheduleCursor]? = nil
    var events: [String: AgentWorkflowEventReceipt]? = nil
    var eventSequence: UInt64? = nil
    var receiptArchive: AgentWorkflowReceiptArchiveManifest? = nil
}

struct AgentWorkflowEventReceipt: Codable, Equatable, Sendable {
    var sequence: UInt64
    var contentDigest: String
    var accountID: String
    var trigger: String
    var owner: UUID?
    var pending: [AgentWorkflowPendingEventTarget]
    var recovery: AgentWorkflowEventRecoveryMetadata? = nil
}

/// Comparison data only; no recovery is authorized until the host revalidates
/// account, route, workflow, persona, session and any platform identity.
public struct AgentWorkflowEventRecoveryMetadata: Codable, Equatable, Sendable {
    public let definition: WorkflowDefinitionRecoveryIdentity
    public let source: Data
    public let accountRevision: UUID?

    public init(definition: WorkflowDefinitionRecoveryIdentity, source: Data, accountRevision: UUID? = nil) {
        self.definition = definition; self.source = source
        self.accountRevision = accountRevision
    }
}

package struct AgentWorkflowPendingEventTarget: Codable, Equatable, Sendable {
    package let workflowID: String
    package let runID: UUID
    package let bindingID: UUID?
    package private(set) var recoveryPersona: QueuedAgentRecoveryIdentity? = nil
    package private(set) var recoverySession: WorkflowSessionRecoveryIdentity? = nil

    init(workflowID: String, runID: UUID, bindingID: UUID?,
         recoveryPersona: QueuedAgentRecoveryIdentity? = nil, recoverySession: WorkflowSessionRecoveryIdentity? = nil) {
        self.workflowID = workflowID
        self.runID = runID
        self.bindingID = bindingID
        self.recoveryPersona = recoveryPersona
        self.recoverySession = recoverySession
    }

    var hasRecoveryIdentity: Bool { recoveryPersona != nil || recoverySession != nil }
    var hasValidSessionIdentity: Bool {
        guard let recoverySession else { return true }
        return recoverySession.isSupported && recoverySession.workflowID == workflowID && recoverySession.bindingID == bindingID
    }
}

/// A snapshot read from the journal. It grants no authority and may go stale
/// before a host validates the account and the event's original permissions.
package struct AgentWorkflowEventRecoveryCandidate: Sendable {
    package let key: String
    package let metadata: AgentWorkflowEventRecoveryMetadata
    let receipt: AgentWorkflowEventReceipt

    package var accountID: String { receipt.accountID }
    package var contentDigest: String { receipt.contentDigest }
    package var trigger: String { receipt.trigger }
    package var targets: [AgentWorkflowPendingEventTarget] { receipt.pending }

    init?(key: String, receipt: AgentWorkflowEventReceipt) {
        guard let metadata = receipt.recovery else { return nil }
        self.key = key
        self.metadata = metadata
        self.receipt = receipt
    }
}

struct AgentWorkflowScheduleCursor: Codable, Equatable, Sendable {
    var expression: String
    var agentID: UUID?
    var createdMilliseconds: Int64
    var timeZoneIdentifier: String
    var nextRun: Date
    var scheduleRevision: UUID? = nil
}

struct AgentWorkflowRunPersistence {
    let url: URL
    private let fileManager: FileManager
    private let afterWrite: @Sendable () throws -> Void
    private let maximumBytes: Int
    private let archiveThreshold: Int
    private let archiveSegmentBytes: Int
    private let afterArchiveWrite: @Sendable () throws -> Void
    private let preserveRecoverablePending: Bool
    private let requireRecoveryAccountRevision: Bool
    static let defaultMaximumBytes = AgentWorkflowLimits.maximumRuns * (AgentWorkflowLimits.maximumBodyBytes + AgentWorkflowLimits.maximumRunFailureBytes + 4_096) + 64 * 1_024 * 1_024

    init(url: URL, fileManager: FileManager, maximumBytes: Int = Self.defaultMaximumBytes,
         afterWrite: @escaping @Sendable () throws -> Void = {}, archiveThreshold: Int = 1_024,
         archiveSegmentBytes: Int = AgentWorkflowReceiptArchive.maximumShardBytes,
         afterArchiveWrite: @escaping @Sendable () throws -> Void = {},
         preserveRecoverablePending: Bool = false, requireRecoveryAccountRevision: Bool = false) {
        self.url = url
        self.fileManager = fileManager
        self.maximumBytes = maximumBytes
        self.afterWrite = afterWrite
        self.archiveThreshold = max(2, archiveThreshold)
        self.archiveSegmentBytes = archiveSegmentBytes
        self.afterArchiveWrite = afterArchiveWrite
        self.preserveRecoverablePending = preserveRecoverablePending
        self.requireRecoveryAccountRevision = requireRecoveryAccountRevision
    }

    func load() throws -> [AgentWorkflowRun] {
        try snapshot()
    }

    private func loadUnlocked() throws -> AgentWorkflowRunDocument {
        guard let data = try AgentWorkflowSafePersistence.read(url, maximumBytes: maximumBytes, fileManager: fileManager) else { return .init(runs: []) }
        guard let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AgentWorkflowError.malformed("run history") }
        if let value = raw["owners"], !(value is [String: Any]) { throw AgentWorkflowError.malformed("run owners") }
        if let value = raw["generations"], !(value is [String: Any]) { throw AgentWorkflowError.malformed("run generations") }
        if let value = raw["schedules"], !(value is [String: Any]) { throw AgentWorkflowError.malformed("workflow schedules") }
        if let value = raw["events"], !(value is [String: Any]) { throw AgentWorkflowError.malformed("workflow events") }
        if raw["eventSequence"] is NSNull { throw AgentWorkflowError.malformed("workflow events") }
        if let value = raw["receiptArchive"], !(value is [String: Any]) { throw AgentWorkflowError.malformed("workflow receipt archive") }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var document = try decoder.decode(AgentWorkflowRunDocument.self, from: data)
        guard (1...AgentWorkflowRunDocument.schemaVersion).contains(document.schemaVersion) else {
            throw AgentWorkflowError.unsupportedSchema(document.schemaVersion)
        }
        guard document.schemaVersion != 1 || document.schedules == nil else { throw AgentWorkflowError.malformed("workflow schedules") }
        guard document.schemaVersion >= 3 || (document.events == nil && document.eventSequence == nil) else { throw AgentWorkflowError.malformed("workflow events") }
        guard document.schemaVersion >= 4 || document.receiptArchive == nil else { throw AgentWorkflowError.malformed("workflow receipt archive") }
        if document.schemaVersion < 6 {
            // Reject even null or unknown-shaped recovery fields in an older
            // schema: legacy binaries would otherwise silently ignore them.
            let rawEvents = raw["events"] as? [String: Any] ?? [:]
            guard rawEvents.values.allSatisfy({ value in
                guard let receipt = value as? [String: Any], receipt["recovery"] == nil,
                      let pending = receipt["pending"] as? [[String: Any]] else { return false }
                return pending.allSatisfy { $0["recoveryPersona"] == nil && $0["recoverySession"] == nil }
            }) else { throw AgentWorkflowError.malformed("workflow recovery metadata") }
        }
        if document.schemaVersion < AgentWorkflowRunDocument.recoverySessionSchemaVersion {
            let rawEvents = raw["events"] as? [String: Any] ?? [:]
            guard rawEvents.values.allSatisfy({ value in
                guard let receipt = value as? [String: Any], let pending = receipt["pending"] as? [[String: Any]] else { return false }
                return pending.allSatisfy { $0["recoverySession"] == nil }
            }) else { throw AgentWorkflowError.malformed("workflow recovery metadata") }
        }
        if document.schemaVersion < AgentWorkflowRunDocument.schemaVersion {
            let rawEvents = raw["events"] as? [String: Any] ?? [:]
            guard rawEvents.values.allSatisfy({ value in
                let recovery = (value as? [String: Any])?["recovery"] as? [String: Any]
                return recovery?["accountRevision"] == nil
            }) else { throw AgentWorkflowError.malformed("workflow recovery metadata") }
        }
        if let archive = document.receiptArchive {
            if let rawArchive = raw["receiptArchive"] as? [String: Any],
               let rawSegments = rawArchive["segments"], !(rawSegments is [String: Any]) {
                throw AgentWorkflowError.malformed("workflow receipt archive")
            }
            guard document.schemaVersion >= 5 || archive.segments == nil else { throw AgentWorkflowError.malformed("workflow receipt archive") }
            func validShard(_ value: AgentWorkflowReceiptArchiveShard) -> Bool {
                value.bytes > 0 && value.bytes <= AgentWorkflowReceiptArchive.maximumShardBytes
                    && value.count > 0 && Self.isDigest(value.digest)
            }
            guard !archive.shards.isEmpty, document.eventSequence != nil,
                  archive.shards.allSatisfy({ key, value in
                      key.utf8.count == 2 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                          && validShard(value)
                  }), archive.segments.map({ segments in
                      !segments.isEmpty && segments.allSatisfy { key, values in
                          archive.shards[key] != nil && !values.isEmpty && values.allSatisfy(validShard)
                      }
                  }) ?? true else { throw AgentWorkflowError.malformed("workflow receipt archive") }
        }
        document.schemaVersion = AgentWorkflowRunDocument.schemaVersion
        _ = try Self.validated(document.runs)
        let running = Set(document.runs.filter { $0.status == .running }.map { $0.id.uuidString })
        guard Set((document.owners ?? [:]).keys).isSubset(of: running),
              (document.generations ?? [:]).allSatisfy({ AgentWorkflow.isSafeIdentifier($0.key) }),
              document.runs.allSatisfy({ $0.generation <= (document.generations?[$0.workflowID] ?? $0.generation) }),
              (document.schedules?.count ?? 0) <= AgentWorkflowLimits.maximumWorkflows,
              (document.schedules ?? [:]).allSatisfy({ key, value in
                  AgentWorkflow.isSafeIdentifier(key) && !value.expression.isEmpty && value.expression.count <= 256
                      && !value.timeZoneIdentifier.isEmpty && value.timeZoneIdentifier.utf8.count <= 256
                      && value.nextRun.timeIntervalSince1970.isFinite
              }), Self.validEvents(document.events ?? [:], sequence: document.eventSequence, runs: document.runs) else {
            throw AgentWorkflowError.malformed("run coordination")
        }
        return document
    }

    private func saveUnlocked(_ document: AgentWorkflowRunDocument) throws {
        _ = try Self.validated(document.runs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        var encodedDocument = document
        // Keep legacy-only histories readable by previous versions. Once
        // recovery metadata is present, older binaries must fail closed.
        let receipts = (document.events ?? [:]).values
        if receipts.contains(where: { $0.recovery?.accountRevision != nil }) {
            encodedDocument.schemaVersion = AgentWorkflowRunDocument.schemaVersion
        } else if receipts.contains(where: { $0.pending.contains { $0.recoverySession != nil } }) {
            encodedDocument.schemaVersion = AgentWorkflowRunDocument.recoverySessionSchemaVersion
        } else if receipts.contains(where: { $0.recovery != nil }) {
            encodedDocument.schemaVersion = AgentWorkflowRunDocument.recoveryMetadataSchemaVersion
        } else {
            encodedDocument.schemaVersion = AgentWorkflowRunDocument.legacyCompatibleSchemaVersion
        }
        var data = try encoder.encode(encodedDocument)
        data.append(0x0A)
        guard data.count <= maximumBytes else { throw AgentWorkflowError.boundsExceeded("persistence file") }
        try AgentWorkflowSafePersistence.write(data, to: url, fileManager: fileManager)
        try afterWrite()
    }

    private func recover(_ document: inout AgentWorkflowRunDocument) throws -> Bool {
        var changed = false
        for index in document.runs.indices where document.runs[index].status == .running {
            let id = document.runs[index].id.uuidString
            if let owner = document.owners?[id], try AgentWorkflowRunLease.isLive(owner, store: url) { continue }
            document.runs[index].status = .failed
            document.runs[index].finishedAt = max(.now, document.runs[index].startedAt)
            document.runs[index].failure = "Interrupted by app restart."
            document.owners?.removeValue(forKey: id)
            changed = true
        }
        let pendingKeys = (document.events ?? [:]).filter { !$0.value.pending.isEmpty }
            .sorted { $0.value.sequence < $1.value.sequence }.map(\.key)
        for key in pendingKeys {
            guard var receipt = document.events?[key], !receipt.pending.isEmpty,
                  let owner = receipt.owner, try !AgentWorkflowRunLease.isLive(owner, store: url) else { continue }
            // Opt-in is for the recovery coordinator only. Existing runtime
            // behavior remains fail-closed until all host fences are wired.
            if preservesPending(receipt) { continue }
            while let target = receipt.pending.first,
                  document.runs.filter({ $0.status == .running }).count < AgentWorkflowLimits.maximumRuns {
                let generation = max(document.generations?[target.workflowID] ?? 0,
                                     document.runs.filter { $0.workflowID == target.workflowID }.map(\.generation).max() ?? 0)
                guard generation < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
                let now = Date()
                var failed = AgentWorkflowRun(id: target.runID, workflowID: target.workflowID, generation: generation + 1,
                    origin: .trigger(receipt.trigger), status: .failed, startedAt: now, finishedAt: now,
                    failure: "Event work was interrupted before it started.")
                failed.outputs = []
                document.runs.append(failed)
                if document.generations == nil { document.generations = [:] }
                document.generations?[target.workflowID] = failed.generation
                receipt.pending.removeFirst()
                try Self.trim(&document)
                changed = true
            }
            if receipt.pending.isEmpty { receipt.owner = nil; receipt.recovery = nil }
            document.events?[key] = receipt
        }
        return changed
    }

    private func preservesPending(_ receipt: AgentWorkflowEventReceipt) -> Bool {
        preserveRecoverablePending && receipt.recovery != nil
            && (!requireRecoveryAccountRevision || receipt.recovery?.accountRevision != nil)
    }

    func snapshot() throws -> [AgentWorkflowRun] {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            if try recover(&document) { try saveUnlocked(document) }
            return document.runs
        }
    }

    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func pendingCount(_ document: AgentWorkflowRunDocument) -> Int {
        (document.events ?? [:]).values.reduce(0) { $0 + $1.pending.count }
    }

    private func archivedReceipt(_ key: String, document: AgentWorkflowRunDocument) throws -> AgentWorkflowEventReceipt? {
        guard Self.isDigest(key) else { throw AgentWorkflowError.malformed("workflow event") }
        return try AgentWorkflowReceiptArchive(store: url, fileManager: fileManager)
            .receipt(key, manifest: document.receiptArchive, sequence: document.eventSequence ?? 0)
    }

    private func archiveCompleted(_ document: inout AgentWorkflowRunDocument) throws {
        let events = document.events ?? [:]
        guard events.count >= archiveThreshold else { return }
        let completed = events.filter { $0.value.pending.isEmpty }
            .sorted { $0.value.sequence < $1.value.sequence }
        let count = min(completed.count, max(0, events.count - archiveThreshold / 2))
        guard count > 0 else { return }
        let selected = completed.prefix(count).map { ($0.key, $0.value) }
        document.receiptArchive = try AgentWorkflowReceiptArchive(store: url, fileManager: fileManager)
            .append(selected, manifest: document.receiptArchive, sequence: document.eventSequence ?? 0,
                    maximumBytes: archiveSegmentBytes)
        try afterArchiveWrite()
        for (key, _) in selected { document.events?.removeValue(forKey: key) }
    }

    private static func validEvents(_ events: [String: AgentWorkflowEventReceipt], sequence: UInt64?, runs: [AgentWorkflowRun]) -> Bool {
        guard events.count <= 100_000 else { return false }
        var ids = Set(runs.map(\.id)), pending = 0
        var sequences = Set<UInt64>()
        for (key, receipt) in events {
            guard isDigest(key), isDigest(receipt.contentDigest), !receipt.accountID.isEmpty,
                  receipt.sequence > 0, receipt.sequence <= (sequence ?? 0), sequences.insert(receipt.sequence).inserted,
                  receipt.accountID.utf8.count <= 1_024, !receipt.trigger.isEmpty, receipt.trigger.count <= 128,
                  (receipt.owner == nil) == receipt.pending.isEmpty,
                  receipt.recovery.map({ !$0.source.isEmpty && $0.source.count <= 4_096 && !receipt.pending.isEmpty }) ?? true,
                  receipt.recovery?.accountRevision == nil || receipt.pending.allSatisfy({ $0.recoverySession != nil }),
                  receipt.recovery != nil || receipt.pending.allSatisfy({ !$0.hasRecoveryIdentity }),
                  Set(receipt.pending.map(\.workflowID)).count == receipt.pending.count else { return false }
            for target in receipt.pending {
                guard AgentWorkflow.isSafeIdentifier(target.workflowID), target.hasValidSessionIdentity, ids.insert(target.runID).inserted else { return false }
                pending += 1
            }
        }
        return pending + runs.filter { $0.status == .running }.count <= AgentWorkflowLimits.maximumRuns
    }

    /// The same delivery identity may be accepted once, even across processes.
    /// It retains no event body and captures the exact workflow targets.
    func enqueueEvent(key: String, contentDigest: String, accountID: String, trigger: String,
                      targets: [AgentWorkflowPendingEventTarget], owner: UUID,
                      recovery: AgentWorkflowEventRecoveryMetadata? = nil) throws -> Bool {
        guard recovery.map({ !$0.source.isEmpty && $0.source.count <= 4_096 && !targets.isEmpty }) ?? true,
              recovery?.accountRevision == nil || targets.allSatisfy({ $0.recoverySession != nil }),
              recovery != nil || targets.allSatisfy({ !$0.hasRecoveryIdentity }),
              Self.isDigest(key), Self.isDigest(contentDigest), !accountID.isEmpty, accountID.utf8.count <= 1_024,
              !trigger.isEmpty, trigger.count <= 128, targets.count <= AgentWorkflowLimits.maximumWorkflows,
              Set(targets.map(\.workflowID)).count == targets.count, Set(targets.map(\.runID)).count == targets.count,
              targets.allSatisfy({ AgentWorkflow.isSafeIdentifier($0.workflowID) && $0.hasValidSessionIdentity }) else {
            throw AgentWorkflowError.malformed("workflow event")
        }
        return try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            let recovered = try recover(&document)
            if let existing = try document.events?[key] ?? archivedReceipt(key, document: document) {
                guard existing.contentDigest == contentDigest, existing.accountID == accountID,
                      existing.trigger == trigger else { throw AgentWorkflowError.concurrentUpdate }
                if recovered { try saveUnlocked(document) }
                return false
            }
            guard Self.pendingCount(document) + document.runs.filter({ $0.status == .running }).count + targets.count
                    <= AgentWorkflowLimits.maximumRuns else { throw AgentWorkflowError.boundsExceeded("workflow event queue") }
            let existingIDs = Set(document.runs.map(\.id) + (document.events ?? [:]).values.flatMap { $0.pending.map(\.runID) })
            guard Set(targets.map(\.runID)).isDisjoint(with: existingIDs) else {
                throw AgentWorkflowError.concurrentUpdate
            }
            let sequence = document.eventSequence ?? 0
            guard sequence < UInt64.max else { throw AgentWorkflowError.boundsExceeded("workflow event sequence") }
            try archiveCompleted(&document)
            guard (document.events?.count ?? 0) < 100_000 else { throw AgentWorkflowError.boundsExceeded("workflow event queue") }
            if document.events == nil { document.events = [:] }
            document.eventSequence = sequence + 1
            document.events?[key] = .init(sequence: sequence + 1, contentDigest: contentDigest, accountID: accountID, trigger: trigger,
                                          owner: targets.isEmpty ? nil : owner, pending: targets, recovery: recovery)
            try saveUnlocked(document)
            return true
        }
    }

    func eventReceipt(key: String) throws -> AgentWorkflowEventReceipt? {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            let document = try loadUnlocked()
            return try document.events?[key] ?? archivedReceipt(key, document: document)
        }
    }

    /// Snapshot only: callers must validate the complete receipt and all
    /// host-owned fences before attempting an atomic claim.
    func recoverableEvents(accountID: String?) throws -> [(key: String, receipt: AgentWorkflowEventReceipt)] {
        guard preserveRecoverablePending, accountID?.isEmpty != true else { throw AgentWorkflowError.persistenceUnsafe }
        return try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            let document = try loadUnlocked()
            var result: [(key: String, receipt: AgentWorkflowEventReceipt)] = []
            for (key, receipt) in document.events ?? [:] {
                guard accountID == nil || receipt.accountID == accountID, preservesPending(receipt),
                      !receipt.pending.isEmpty, let owner = receipt.owner,
                      try !AgentWorkflowRunLease.isLive(owner, store: url) else { continue }
                result.append((key: key, receipt: receipt))
            }
            return result.sorted { $0.receipt.sequence < $1.receipt.sequence }
        }
    }

    /// Caller must hold every account, persona, definition, source and session
    /// fence while claiming. Never turn a running reservation into a retry.
    /// Exact receipt comparison fences ABA and competing process owners.
    func claimRecoverableEvent(key: String, expected: AgentWorkflowEventReceipt,
                               accountID: String, owner: AgentWorkflowRunLease) throws -> Bool {
        guard preservesPending(expected), Self.isDigest(key), expected.accountID == accountID,
              !expected.pending.isEmpty, let previous = expected.owner else {
            throw AgentWorkflowError.persistenceUnsafe
        }
        return try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            guard document.events?[key] == expected,
                  try !AgentWorkflowRunLease.isLive(previous, store: url),
                  try AgentWorkflowRunLease.isLive(owner.id, store: url) else { return false }
            var claimed = expected
            claimed.owner = owner.id
            document.events?[key] = claimed
            try saveUnlocked(document)
            return true
        }
    }

    /// Discard only the selected unstarted targets of the exact abandoned
    /// receipt. Never replace the owner of a live process.
    func retireRecoverableTargets(key: String, expected: AgentWorkflowEventReceipt,
                                  runIDs: Set<UUID>, accountID: String) throws -> [AgentWorkflowRun]? {
        guard preservesPending(expected), Self.isDigest(key), expected.accountID == accountID,
              let previous = expected.owner, !runIDs.isEmpty,
              runIDs.isSubset(of: Set(expected.pending.map(\.runID))) else {
            throw AgentWorkflowError.persistenceUnsafe
        }
        return try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            guard document.events?[key] == expected,
                  try !AgentWorkflowRunLease.isLive(previous, store: url) else { return nil }
            var receipt = expected
            for target in receipt.pending where runIDs.contains(target.runID) {
                try Self.recordRetiredTarget(target, trigger: receipt.trigger, cancelled: true, document: &document)
            }
            receipt.pending.removeAll { runIDs.contains($0.runID) }
            if receipt.pending.isEmpty { receipt.owner = nil; receipt.recovery = nil }
            document.events?[key] = receipt
            try saveUnlocked(document)
            return document.runs
        }
    }

    /// A queued target and its running record change together. Busy workflows
    /// stay queued rather than interrupting an existing run.
    func admitEvent(key: String, target: AgentWorkflowPendingEventTarget, owner: UUID,
                    minimumGeneration: UInt64) throws -> (AgentWorkflowRun, [AgentWorkflowRun])? {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            let changed = try recover(&document)
            guard var receipt = document.events?[key], receipt.owner == owner,
                  let index = receipt.pending.firstIndex(of: target) else { throw AgentWorkflowError.concurrentUpdate }
            if document.runs.contains(where: { $0.workflowID == target.workflowID && $0.status == .running }) {
                if changed { try saveUnlocked(document) }
                return nil
            }
            if (document.events ?? [:]).values.contains(where: { $0.sequence < receipt.sequence
                && $0.pending.contains(where: { $0.workflowID == target.workflowID }) }) {
                if changed { try saveUnlocked(document) }
                return nil
            }
            let previous = max(minimumGeneration, document.generations?[target.workflowID] ?? 0,
                               document.runs.filter { $0.workflowID == target.workflowID }.map(\.generation).max() ?? 0)
            guard previous < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
            let run = AgentWorkflowRun(id: target.runID, workflowID: target.workflowID, generation: previous + 1,
                                       origin: .trigger(receipt.trigger))
            receipt.pending.remove(at: index)
            if receipt.pending.isEmpty { receipt.owner = nil; receipt.recovery = nil }
            document.events?[key] = receipt
            document.runs.append(run)
            if document.owners == nil { document.owners = [:] }; document.owners?[run.id.uuidString] = owner
            if document.generations == nil { document.generations = [:] }; document.generations?[target.workflowID] = run.generation
            try Self.trim(&document)
            try saveUnlocked(document)
            return (run, document.runs)
        }
    }

    /// Retiring unstarted work is storage-only and may proceed after the
    /// originating account or definition lease has been revoked.
    func retireEvent(key: String, target: AgentWorkflowPendingEventTarget, owner: UUID,
                     cancelled: Bool) throws -> [AgentWorkflowRun] {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            var changed = try recover(&document)
            guard var receipt = try document.events?[key] ?? archivedReceipt(key, document: document) else { throw AgentWorkflowError.concurrentUpdate }
            guard let index = receipt.pending.firstIndex(of: target) else {
                if let runIndex = document.runs.firstIndex(where: { $0.id == target.runID && $0.status == .running }) {
                    guard document.owners?[target.runID.uuidString] == owner else { throw AgentWorkflowError.concurrentUpdate }
                    document.runs[runIndex].status = cancelled ? .cancelled : .failed
                    document.runs[runIndex].finishedAt = max(Date(), document.runs[runIndex].startedAt)
                    document.runs[runIndex].failure = cancelled ? "Event work was cancelled before it started." : "Event work became unavailable before it started."
                    document.owners?.removeValue(forKey: target.runID.uuidString)
                    changed = true
                }
                if changed { try saveUnlocked(document) }
                return document.runs
            }
            guard receipt.owner == owner else { throw AgentWorkflowError.concurrentUpdate }
            try Self.recordRetiredTarget(target, trigger: receipt.trigger, cancelled: cancelled, document: &document)
            receipt.pending.remove(at: index)
            if receipt.pending.isEmpty { receipt.owner = nil; receipt.recovery = nil }
            document.events?[key] = receipt
            try saveUnlocked(document)
            return document.runs
        }
    }

    private static func recordRetiredTarget(_ target: AgentWorkflowPendingEventTarget, trigger: String,
                                            cancelled: Bool, document: inout AgentWorkflowRunDocument) throws {
        let previous = max(document.generations?[target.workflowID] ?? 0,
                           document.runs.filter { $0.workflowID == target.workflowID }.map(\.generation).max() ?? 0)
        guard previous < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
        let now = Date()
        let run = AgentWorkflowRun(id: target.runID, workflowID: target.workflowID, generation: previous + 1,
            origin: .trigger(trigger), status: cancelled ? .cancelled : .failed, startedAt: now, finishedAt: now,
            failure: cancelled ? "Event work was cancelled before it started." : "Event work became unavailable before it started.")
        document.runs.append(run)
        if document.generations == nil { document.generations = [:] }
        document.generations?[target.workflowID] = run.generation
        try trim(&document)
    }

    /// Called with the current library lease held. Removed and disabled
    /// workflows must not retain cursors that a later workflow could inherit.
    func retainSchedules(_ ids: Set<String>) throws {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            let original = document.schedules ?? [:]
            let retained = original.filter { ids.contains($0.key) }
            if retained != original {
                document.schedules = retained.isEmpty ? nil : retained
                try saveUnlocked(document)
            }
        }
    }

    /// Cursor advancement and the running record share one atomic write.
    /// A crash after admission therefore cannot re-admit the same occurrence.
    func schedule(runID: UUID, workflowID: String, identity: AgentWorkflowScheduleCursor,
                  now: Date, owner: UUID, minimumGeneration: UInt64, allowRun: Bool)
        throws -> (next: Date, run: AgentWorkflowRun?, history: [AgentWorkflowRun]) {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            var changed = try recover(&document)
            let previous = document.schedules?[workflowID]
            let matches = previous.map { cursor in
                cursor.expression == identity.expression && cursor.agentID == identity.agentID
                    && cursor.createdMilliseconds == identity.createdMilliseconds
                    && cursor.timeZoneIdentifier == identity.timeZoneIdentifier
                    && cursor.scheduleRevision == identity.scheduleRevision
            } ?? false
            if !matches {
                guard previous != nil || (document.schedules?.count ?? 0) < AgentWorkflowLimits.maximumWorkflows else {
                    throw AgentWorkflowError.boundsExceeded("workflow schedules")
                }
                if document.schedules == nil { document.schedules = [:] }
                document.schedules?[workflowID] = identity
                changed = true
            }
            guard let due = document.schedules?[workflowID]?.nextRun else { throw AgentWorkflowError.malformed("workflow schedules") }
            guard allowRun, due <= now,
                  !document.runs.contains(where: { $0.workflowID == workflowID && $0.status == .running }),
                  Self.pendingCount(document) + document.runs.filter({ $0.status == .running }).count < AgentWorkflowLimits.maximumRuns else {
                if changed { try saveUnlocked(document) }
                return (due, nil, document.runs)
            }
            let generation = max(minimumGeneration, document.generations?[workflowID] ?? 0,
                                 document.runs.filter { $0.workflowID == workflowID }.map(\.generation).max() ?? 0)
            guard generation < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
            let origin = AgentWorkflowRunOrigin.trigger("schedule:\(identity.expression)")
            let run = AgentWorkflowRun(id: runID, workflowID: workflowID, generation: generation + 1, origin: origin)
            document.runs.append(run)
            if document.owners == nil { document.owners = [:] }
            document.owners?[runID.uuidString] = owner
            if document.generations == nil { document.generations = [:] }
            document.generations?[workflowID] = run.generation
            document.schedules?[workflowID]?.nextRun = identity.nextRun
            try Self.trim(&document)
            try saveUnlocked(document)
            return (identity.nextRun, run, document.runs)
        }
    }

    func reserve(runID: UUID, workflowID: String, origin: AgentWorkflowRunOrigin, owner: UUID,
                 minimumGeneration: UInt64) throws -> (AgentWorkflowRun, [AgentWorkflowRun]) {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            _ = try recover(&document)
            if case .replay(let source) = origin {
                guard document.runs.contains(where: { $0.id == source && $0.workflowID == workflowID && $0.status.isTerminal }),
                      !document.runs.contains(where: { if case .replay(let id) = $0.origin { id == source } else { false } }) else {
                    throw AgentWorkflowError.replayRejected
                }
            }
            guard !document.runs.contains(where: { $0.workflowID == workflowID && $0.status == .running
                && document.owners?[$0.id.uuidString] != owner }) else { throw AgentWorkflowError.concurrentUpdate }
            guard Self.pendingCount(document) + document.runs.filter({ $0.status == .running }).count < AgentWorkflowLimits.maximumRuns else {
                throw AgentWorkflowError.boundsExceeded("run history")
            }
            let previous = max(minimumGeneration, document.generations?[workflowID] ?? 0,
                               document.runs.filter { $0.workflowID == workflowID }.map(\.generation).max() ?? 0)
            guard previous < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
            let run = AgentWorkflowRun(id: runID, workflowID: workflowID, generation: previous + 1, origin: origin)
            document.runs.append(run)
            if document.owners == nil { document.owners = [:] }
            document.owners?[run.id.uuidString] = owner
            if document.generations == nil { document.generations = [:] }
            document.generations?[workflowID] = run.generation
            try Self.trim(&document)
            try saveUnlocked(document)
            return (run, document.runs)
        }
    }

    func reservation(id: UUID, workflowID: String, origin: AgentWorkflowRunOrigin, owner: UUID) throws -> (AgentWorkflowRun, [AgentWorkflowRun])? {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            let document = try loadUnlocked()
            guard let run = document.runs.first(where: { $0.id == id }) else { return nil }
            guard run.workflowID == workflowID, run.origin == origin, run.status == .running,
                  document.owners?[id.uuidString] == owner else { throw AgentWorkflowError.concurrentUpdate }
            return (run, document.runs)
        }
    }

    func abandonReservation(id: UUID, owner: UUID) throws -> [AgentWorkflowRun] {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            var changed = try recover(&document)
            if let index = document.runs.firstIndex(where: { $0.id == id }) {
                if document.runs[index].status == .failed,
                   document.runs[index].failure == "Could not confirm workflow admission.",
                   document.owners?[id.uuidString] == nil {
                    if changed { try saveUnlocked(document) }
                    return document.runs
                }
                guard document.runs[index].status == .running, document.owners?[id.uuidString] == owner else {
                    throw AgentWorkflowError.concurrentUpdate
                }
                document.runs[index].status = .failed
                document.runs[index].finishedAt = max(.now, document.runs[index].startedAt)
                document.runs[index].failure = "Could not confirm workflow admission."
                document.owners?.removeValue(forKey: id.uuidString)
                changed = true
            }
            if changed { try saveUnlocked(document) }
            return document.runs
        }
    }

    func finish(_ run: AgentWorkflowRun, owner: UUID, admitted: Bool) throws -> [AgentWorkflowRun] {
        try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: fileManager) {
            var document = try loadUnlocked()
            _ = try recover(&document)
            if let existing = document.runs.first(where: { $0.id == run.id }), existing.status.isTerminal {
                guard Self.sameTerminal(existing, run) else { throw AgentWorkflowError.concurrentUpdate }
                return document.runs
            }
            if admitted {
                guard let index = document.runs.firstIndex(where: { $0.id == run.id }),
                      document.runs[index].status == .running,
                      document.owners?[run.id.uuidString] == owner else { throw AgentWorkflowError.concurrentUpdate }
                document.runs[index] = run
                document.owners?.removeValue(forKey: run.id.uuidString)
            } else {
                guard !document.runs.contains(where: { $0.id == run.id }) else { throw AgentWorkflowError.concurrentUpdate }
                if case .replay(let source) = run.origin,
                   document.runs.contains(where: { if case .replay(let id) = $0.origin { id == source } else { false } }) {
                    throw AgentWorkflowError.replayRejected
                }
                document.runs.append(run)
            }
            try Self.trim(&document)
            try saveUnlocked(document)
            return document.runs
        }
    }

    private static func sameTerminal(_ left: AgentWorkflowRun, _ right: AgentWorkflowRun) -> Bool {
        left.id == right.id && left.workflowID == right.workflowID && left.generation == right.generation
            && left.origin == right.origin && left.status == right.status && left.outputs == right.outputs
            && left.failure == right.failure && abs(left.startedAt.timeIntervalSince(right.startedAt)) < 0.001
            && left.finishedAt.flatMap { a in right.finishedAt.map { abs(a.timeIntervalSince($0)) < 0.001 } } == true
    }

    private static func trim(_ document: inout AgentWorkflowRunDocument) throws {
        while document.runs.count > AgentWorkflowLimits.maximumRuns {
            guard let index = document.runs.firstIndex(where: { $0.status.isTerminal }) else {
                throw AgentWorkflowError.boundsExceeded("run history")
            }
            document.runs.remove(at: index)
        }
    }

    private static func validated(_ runs: [AgentWorkflowRun]) throws -> [AgentWorkflowRun] {
        guard runs.count <= AgentWorkflowLimits.maximumRuns else { throw AgentWorkflowError.boundsExceeded("run history") }
        var ids = Set<UUID>()
        for run in runs {
            guard ids.insert(run.id).inserted, AgentWorkflow.isSafeIdentifier(run.workflowID) else {
                throw AgentWorkflowError.malformed("run history identity")
            }
            let outputBytes = run.outputs.reduce(0) { $0 + $1.utf8.count }
            guard outputBytes <= AgentWorkflowLimits.maximumBodyBytes,
                  (run.failure?.utf8.count ?? 0) <= AgentWorkflowLimits.maximumRunFailureBytes else {
                throw AgentWorkflowError.boundsExceeded("run history record")
            }
        }
        return runs
    }
}
