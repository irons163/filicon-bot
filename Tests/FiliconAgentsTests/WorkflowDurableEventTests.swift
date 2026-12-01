import Foundation
import CryptoKit
import Darwin
import Testing
@testable import FiliconAgents

private actor DurableEventCounter: AgentWorkflowStepExecutor {
    private(set) var runs: [UUID] = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        runs.append(request.runID)
        return "done"
    }
}

private final class EventWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = true
    func afterWrite() throws {
        let fail = lock.withLock { let value = armed; armed = false; return value }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class AdmitOnceRecoveryFence: @unchecked Sendable {
    private let lock = NSLock()
    private var wasChecked = false

    func commit(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard !wasChecked else { throw CancellationError() }
            wasChecked = true
            try operation()
        }
    }
}

private final class RecoveryLeaseReadFault: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0
    private var armed = false

    func failNextTwoReadsOnce() {
        lock.withLock {
            guard !armed else { return }
            armed = true
            remaining = 2
        }
    }

    func commit(_ operation: () throws -> Void) throws {
        let failed = lock.withLock {
            guard remaining > 0 else { return false }
            remaining -= 1
            return true
        }
        if failed { throw CocoaError(.fileReadUnknown) }
        try operation()
    }
}

@Suite("Durable workflow event admission")
struct WorkflowDurableEventTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appending(path: "workflow-durable-event-\(UUID())") }
    private let key = String(repeating: "a", count: 64)
    private let digest = String(repeating: "b", count: 64)
    private let trigger = "connector:00000000-0000-0000-0000-000000000011:push"

    @Test func accountRecoveryAuthorityPreservesOneScopeAndRevokesAnAwayAndBackTransition() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflow-recovery-account.json")
        let original = WorkflowRecoveryAccountAuthority(url: file)
        let local = try #require(try original.activate(accountID: "local", loginRevision: nil, after: nil))
        let reopened = WorkflowRecoveryAccountAuthority(url: file)
        let oldObservation = try reopened.observe()
        let reopenedRevision = try reopened.activate(accountID: "local", loginRevision: nil, after: oldObservation)
        #expect(reopenedRevision == local)
        #expect(throws: CancellationError.self) {
            try original.commit(revision: local, expiresAt: .distantPast) { Issue.record("Expired scope committed") }
        }
        let login = UUID()
        #expect(try reopened.activate(accountID: "fixture-account", loginRevision: login, after: oldObservation) == nil)
        try original.revoke()
        #expect(throws: CancellationError.self) {
            try reopened.activate(accountID: "local", loginRevision: nil, after: oldObservation)
        }
        let signed = try #require(try reopened.activate(accountID: "fixture-account", loginRevision: login, after: reopened.observe()))
        #expect(try original.activate(accountID: "local", loginRevision: nil, after: original.observe()) == nil)
        try original.commit(revision: signed, expiresAt: .distantFuture) {}
        try reopened.revoke()
        let nextLocal = try #require(try original.activate(accountID: "local", loginRevision: nil, after: original.observe()))
        #expect(nextLocal != local)
        #expect(throws: CancellationError.self) {
            try reopened.commit(revision: local, expiresAt: nil) { Issue.record("Revoked scope committed") }
        }
    }

    @Test func archiveReadDistinguishesIOFailureFromTruncatedData() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(directory) }
        do {
            _ = try AgentWorkflowReceiptArchive.read(directory, length: 1)
            Issue.record("Expected the real directory read to fail")
        } catch let error as POSIXError {
            #expect(error.code == .EISDIR)
        } catch {
            Issue.record("Expected a POSIX read error, got \(error)")
        }
        let empty = root.appending(path: "empty")
        try Data().write(to: empty)
        let fd = Darwin.open(empty.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
            try AgentWorkflowReceiptArchive.read(fd, length: 1)
        }
        #expect(try AgentWorkflowReceiptArchive.read(fd, length: 0).isEmpty)
        #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
            try AgentWorkflowReceiptArchive.read(fd, length: -1)
        }
        #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
            try AgentWorkflowReceiptArchive.read(fd, length: AgentWorkflowReceiptArchive.maximumShardBytes + 1)
        }
    }

    @Test func aFullReceiptShardRollsOverWithoutLosingDeduplication() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                archiveSegmentBytes: 768)
        let keys = (0..<20).map { String(format: "%064x", $0) }
        for key in keys {
            #expect(try store.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                           targets: [], owner: owner.id))
        }
        let document = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        let manifest = try #require(document.receiptArchive)
        let directory = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: manifest.id))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count > 1)
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                   archiveSegmentBytes: 768)
        for key in keys {
            #expect(try !reopened.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                               targets: [], owner: owner.id))
        }
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try reopened.enqueueEvent(key: keys[0], contentDigest: String(repeating: "c", count: 64), accountID: "local",
                                      trigger: trigger, targets: [], owner: owner.id)
        }
    }

    @Test func oneLegacyMigrationCanCreateManySegments() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let keys = (0..<31).map { String(format: "%064x", $0) }
        var events: [String: AgentWorkflowEventReceipt] = [:]
        for index in 0..<30 {
            events[keys[index]] = .init(sequence: UInt64(index + 1), contentDigest: digest, accountID: "local",
                                        trigger: trigger, owner: nil, pending: [])
        }
        var legacy = AgentWorkflowRunDocument(runs: [], events: events, eventSequence: 30)
        legacy.schemaVersion = 4
        try JSONEncoder().encode(legacy).write(to: file)
        let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                archiveSegmentBytes: 768)
        #expect(try store.enqueueEvent(key: keys[30], contentDigest: digest, accountID: "local", trigger: trigger,
                                       targets: [], owner: owner.id))
        let result = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect((result.receiptArchive?.segments?["00"]?.count ?? 0) >= 5)
        for key in keys {
            #expect(try !store.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                            targets: [], owner: owner.id))
        }
    }

    @Test func interruptedSegmentRolloverCanBeRetriedWithoutLosingReceipts() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                archiveSegmentBytes: 768)
        let keys = (0..<9).map { String(format: "%064x", $0) }
        func insert(_ index: Int, using persistence: AgentWorkflowRunPersistence) throws -> Bool {
            try persistence.enqueueEvent(key: keys[index], contentDigest: digest, accountID: "local", trigger: trigger,
                                         targets: [], owner: owner.id)
        }
        for index in 0..<6 { #expect(try insert(index, using: store)) }
        let before = try Data(contentsOf: file)
        let prior = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: before)
        #expect(prior.receiptArchive?.segments?.isEmpty ?? true)
        let fault = EventWriteFault()
        let interrupted = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
            archiveSegmentBytes: 768, afterArchiveWrite: { try fault.afterWrite() })
        #expect(throws: (any Error).self) { try insert(6, using: interrupted) }
        #expect(try Data(contentsOf: file) == before)
        for index in 0..<6 { #expect(try !insert(index, using: store)) }
        #expect(try insert(6, using: store))
        let after = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect(after.receiptArchive?.segments?["00"]?.isEmpty == false)
        for index in 0...6 { #expect(try !insert(index, using: store)) }
    }

    @Test(arguments: ["missing", "corrupt", "symlink"])
    func damagedRolloverSegmentRejectsEvenEarlierReceipts(mode: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                archiveSegmentBytes: 768)
        let keys = (0..<12).map { String(format: "%064x", $0) }
        for key in keys {
            #expect(try store.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                           targets: [], owner: owner.id))
        }
        let before = try Data(contentsOf: file)
        let manifest = try #require(JSONDecoder().decode(AgentWorkflowRunDocument.self, from: before).receiptArchive)
        #expect(manifest.segments?["00"]?.isEmpty == false)
        let directory = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: manifest.id))
        let segment = directory.appending(path: "00.1")
        switch mode {
        case "missing": try FileManager.default.removeItem(at: segment)
        case "corrupt": var bytes = try Data(contentsOf: segment); bytes[0] ^= 1; try bytes.write(to: segment)
        case "symlink":
            let target = root.appending(path: "replacement"); try Data(contentsOf: segment).write(to: target)
            try FileManager.default.removeItem(at: segment)
            try FileManager.default.createSymbolicLink(at: segment, withDestinationURL: target)
        default: Issue.record("Unexpected corruption mode")
        }
        #expect(throws: (any Error).self) { try store.eventReceipt(key: keys[0]) }
        #expect(throws: (any Error).self) {
            try store.enqueueEvent(key: String(format: "%064x", 999), contentDigest: digest, accountID: "local",
                                   trigger: trigger, targets: [], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func legacyArchiveUpgradesAndRejectsSegmentsClaimedByOldSchema() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                archiveSegmentBytes: 768)
        let keys = (0..<7).map { String(format: "%064x", $0) }
        for key in keys.prefix(5) {
            #expect(try store.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                           targets: [], owner: owner.id))
        }
        var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        legacy["schemaVersion"] = 4
        let oldBytes = try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys]); try oldBytes.write(to: file)
        #expect(try store.eventReceipt(key: keys[0]) != nil)
        #expect(try store.enqueueEvent(key: keys[5], contentDigest: digest, accountID: "local", trigger: trigger,
                                       targets: [], owner: owner.id))
        let upgraded = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect(upgraded.schemaVersion == 5)
        var archive = try #require(legacy["receiptArchive"] as? [String: Any])
        let shards = try #require(archive["shards"] as? [String: Any])
        archive["segments"] = ["00": [try #require(shards["00"])]]
        legacy["receiptArchive"] = archive
        try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys]).write(to: file)
        #expect(throws: (any Error).self) { try store.eventReceipt(key: keys[0]) }
    }

    @Test(arguments: ["orphan", "empty", "null", "invalid-size"])
    func malformedSegmentManifestsAreRejectedBeforeFileAccess(mode: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json")
        let shard: [String: Any] = ["bytes": 1, "count": 1, "digest": String(repeating: "a", count: 64)]
        let segments: Any
        switch mode {
        case "orphan": segments = ["ff": [shard]]
        case "empty": segments = ["00": []]
        case "null": segments = NSNull()
        case "invalid-size": segments = ["00": [["bytes": 128 * 1_024 * 1_024 + 1, "count": 1,
                                                   "digest": String(repeating: "a", count: 64)]]]
        default: Issue.record("Unexpected mode"); return
        }
        let manifest: [String: Any] = ["id": UUID().uuidString, "shards": ["00": shard], "segments": segments]
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 5, "runs": [], "eventSequence": 1,
                                                   "events": [:], "receiptArchive": manifest]).write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
            try persistence.eventReceipt(key: String(repeating: "0", count: 64))
        }
    }

    @Test(arguments: ["valid", "unused-shard", "duplicate", "wrong-shard", "owner", "pending", "future-sequence", "invalid-digest", "missing-newline", "wrong-count", "bad-checksum", "missing", "symlink", "hardlink", "file-permissions", "directory-symlink", "directory-permissions", "missing-directory", "missing-directory-unused-shard", "directory-symlink-unused-shard", "directory-permissions-unused-shard"])
    func archiveReaderValidatesTheCommittedReceiptBytes(mode: String) throws {
        // Synthetic, unprotected fixture: this exercises read-only validation
        // independently of the operating system's current lock state.
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json"), id = UUID(), shard = "00"
        let directory = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: id))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let recordKey = (mode == "wrong-shard" ? "01" : "00") + String(repeating: "0", count: 62)
        var receipt: [String: Any] = ["sequence": mode == "future-sequence" ? 2 : 1,
            "contentDigest": mode == "invalid-digest" ? "bad" : digest,
            "accountID": "local", "trigger": trigger, "pending": []]
        if mode == "owner" { receipt["owner"] = UUID().uuidString }
        if mode == "pending" {
            receipt["pending"] = [["workflowID": "fixture", "runID": UUID().uuidString]]
        }
        let line = try JSONSerialization.data(withJSONObject: ["key": recordKey, "receipt": receipt], options: [.sortedKeys])
        var contents = line
        if mode != "missing-newline" { contents.append(0x0a) }
        if mode == "duplicate" { contents.append(line); contents.append(0x0a) }
        let archiveFile = directory.appending(path: shard)
        try contents.write(to: archiveFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveFile.path)
        switch mode {
        case "missing": try FileManager.default.removeItem(at: archiveFile)
        case "symlink":
            let target = root.appending(path: "substitute"); try contents.write(to: target)
            try FileManager.default.removeItem(at: archiveFile)
            try FileManager.default.createSymbolicLink(at: archiveFile, withDestinationURL: target)
        case "hardlink": try FileManager.default.linkItem(at: archiveFile, to: root.appending(path: "hardlink"))
        case "file-permissions": try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: archiveFile.path)
        case "directory-symlink", "directory-symlink-unused-shard":
            let target = root.appending(path: "moved-archive")
            try FileManager.default.moveItem(at: directory, to: target)
            try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: target)
        case "directory-permissions", "directory-permissions-unused-shard": try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        case "missing-directory", "missing-directory-unused-shard": try FileManager.default.removeItem(at: directory)
        default: break
        }
        let checksum = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        let count = mode == "duplicate" || mode == "wrong-count" ? 2 : 1
        let manifest = AgentWorkflowReceiptArchiveManifest(id: id, shards: [shard: .init(bytes: contents.count, count: count,
            digest: mode == "bad-checksum" ? String(repeating: "f", count: 64) : checksum)])
        let archive = AgentWorkflowReceiptArchive(store: file, fileManager: .default)
        if mode == "valid" {
            let found = try #require(try archive.receipt(recordKey, manifest: manifest, sequence: 1))
            #expect(found.sequence == 1 && found.contentDigest == digest && found.accountID == "local")
            #expect(found.trigger == trigger && found.owner == nil && found.pending.isEmpty)
        } else if mode == "unused-shard" {
            #expect(try archive.receipt("ff" + String(repeating: "0", count: 62), manifest: manifest, sequence: 1) == nil)
        } else {
            let lookupKey = (mode.hasSuffix("unused-shard") ? "ff" : "00") + String(repeating: "0", count: 62)
            #expect(throws: (any Error).self) { try archive.receipt(lookupKey, manifest: manifest, sequence: 1) }
        }
    }

    @Test(arguments: ["invalid-unmatched", "duplicate-unmatched", "append-existing"])
    func archiveScanChecksUnmatchedRecordsAndExistingAppendKeys(mode: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json"), archiveID = UUID()
        let directory = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: archiveID))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let firstKey = String(format: "%064x", 1), secondKey = String(format: "%064x", 2)
        func line(key: String, sequence: Int, contentDigest: String) throws -> Data {
            let receipt: [String: Any] = ["sequence": sequence, "contentDigest": contentDigest, "accountID": "local",
                                          "trigger": trigger, "pending": []]
            var data = try JSONSerialization.data(withJSONObject: ["key": key, "receipt": receipt], options: [.sortedKeys])
            data.append(0x0a)
            return data
        }
        var bytes = try line(key: firstKey, sequence: 1, contentDigest: digest)
        bytes.append(try line(key: secondKey, sequence: 2, contentDigest: mode == "invalid-unmatched" ? "invalid" : digest))
        if mode == "duplicate-unmatched" { bytes.append(try line(key: secondKey, sequence: 3, contentDigest: digest)) }
        let archiveFile = directory.appending(path: "00"); try bytes.write(to: archiveFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveFile.path)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let count = mode == "duplicate-unmatched" ? 3 : 2
        let manifest = AgentWorkflowReceiptArchiveManifest(id: archiveID, shards: ["00": .init(bytes: bytes.count, count: count, digest: hash)])
        let archive = AgentWorkflowReceiptArchive(store: file, fileManager: .default)
        if mode == "append-existing" {
            let receipt = AgentWorkflowEventReceipt(sequence: 3, contentDigest: digest, accountID: "local",
                                                     trigger: trigger, owner: nil, pending: [])
            #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
                try archive.append([(secondKey, receipt)], manifest: manifest, sequence: 3)
            }
        } else {
            #expect(throws: AgentWorkflowError.malformed("workflow receipt archive")) {
                try archive.receipt(firstKey, manifest: manifest, sequence: 3)
            }
        }
        #expect(try Data(contentsOf: archiveFile) == bytes)
    }

    @Test func interruptedArchiveTailDoesNotSupersedeTheCommittedJournal() throws {
        // The fixture models bytes left after an interrupted append; no
        // protected files or production stores are modified.
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json"), archiveID = UUID()
        let directory = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: archiveID))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let oldKey = "00" + String(repeating: "0", count: 62)
        let tailKey = "00" + String(repeating: "1", count: 62)
        let liveKey = "11" + String(repeating: "0", count: 62)
        let oldReceipt: [String: Any] = ["sequence": 1, "contentDigest": digest, "accountID": "local",
                                         "trigger": trigger, "pending": []]
        var committed = try JSONSerialization.data(withJSONObject: ["key": oldKey, "receipt": oldReceipt], options: [.sortedKeys])
        committed.append(0x0a)
        var bytes = committed
        bytes.append(try JSONSerialization.data(withJSONObject: ["key": tailKey, "receipt": oldReceipt], options: [.sortedKeys]))
        bytes.append(0x0a)
        let archiveFile = directory.appending(path: "00"); try bytes.write(to: archiveFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveFile.path)
        let uncommittedSegment = directory.appending(path: "00.1")
        try bytes.write(to: uncommittedSegment)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: uncommittedSegment.path)
        let checksum = SHA256.hash(data: committed).map { String(format: "%02x", $0) }.joined()
        let manifest = AgentWorkflowReceiptArchiveManifest(id: archiveID, shards: ["00": .init(bytes: committed.count, count: 1, digest: checksum)])
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        let live = AgentWorkflowEventReceipt(sequence: 2, contentDigest: digest, accountID: "local", trigger: trigger,
                                             owner: UUID(), pending: [target])
        try JSONEncoder().encode(AgentWorkflowRunDocument(runs: [], events: [liveKey: live], eventSequence: 2,
                                                         receiptArchive: manifest)).write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        #expect(try persistence.eventReceipt(key: oldKey)?.sequence == 1)
        #expect(try persistence.eventReceipt(key: liveKey)?.pending == [target])
        #expect(try persistence.eventReceipt(key: tailKey) == nil)
        #expect(try Data(contentsOf: archiveFile) == bytes)
        #expect(try Data(contentsOf: uncommittedSegment) == bytes)
    }

    @Test func aFullPendingQueueDoesNotStartAnUncommittableArchive() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let keys = (0..<7).map { String(format: "%064x", $0) }
        var events: [String: AgentWorkflowEventReceipt] = [:]
        for index in 0..<6 {
            let targets = index < 2 ? (0..<100).map { target in
                AgentWorkflowPendingEventTarget(workflowID: "workflow-\(target)", runID: UUID(), bindingID: nil)
            } : []
            events[keys[index]] = .init(sequence: UInt64(index + 1), contentDigest: digest, accountID: "local",
                                        trigger: trigger, owner: targets.isEmpty ? nil : owner.id, pending: targets)
        }
        let fixture = try JSONEncoder().encode(AgentWorkflowRunDocument(runs: [], events: events, eventSequence: 6))
        try fixture.write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let overflow = AgentWorkflowPendingEventTarget(workflowID: "overflow", runID: UUID(), bindingID: nil)
        #expect(throws: AgentWorkflowError.boundsExceeded("workflow event queue")) {
            try persistence.enqueueEvent(key: keys[6], contentDigest: digest, accountID: "local", trigger: trigger,
                                         targets: [overflow], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == fixture)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!names.contains { $0.hasPrefix(".workflow-receipts.") })
    }

    @Test(arguments: ["duplicate-run", "sequence-exhausted"])
    func invalidAdmissionDoesNotStartAnUncommittableArchive(mode: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let keys = (0..<6).map { String(format: "%064x", $0) }
        let existing = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        var events: [String: AgentWorkflowEventReceipt] = [:]
        for index in 0..<5 {
            let pending = index == 0 ? [existing] : []
            events[keys[index]] = .init(sequence: UInt64(index + 1), contentDigest: digest, accountID: "local",
                                        trigger: trigger, owner: pending.isEmpty ? nil : owner.id, pending: pending)
        }
        let sequence: UInt64 = mode == "sequence-exhausted" ? .max : 5
        let fixture = try JSONEncoder().encode(AgentWorkflowRunDocument(runs: [], events: events, eventSequence: sequence))
        try fixture.write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let target = mode == "duplicate-run" ? existing : .init(workflowID: "other", runID: UUID(), bindingID: nil)
        if mode == "duplicate-run" {
            #expect(throws: AgentWorkflowError.concurrentUpdate) {
                try persistence.enqueueEvent(key: keys[5], contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id)
            }
        } else {
            #expect(throws: AgentWorkflowError.boundsExceeded("workflow event sequence")) {
                try persistence.enqueueEvent(key: keys[5], contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id)
            }
        }
        #expect(try Data(contentsOf: file) == fixture)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!names.contains { $0.hasPrefix(".workflow-receipts.") })
    }

    @Test func completedReceiptsDoNotPermanentlyBlockNewEvents() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json")
        var fixture = Data("{\"schemaVersion\":3,\"runs\":[],\"eventSequence\":100000,\"events\":{".utf8)
        for index in 0..<100_000 {
            if index > 0 { fixture.append(44) }
            let oldKey = String(format: "%064x", index)
            fixture.append(Data("\"\(oldKey)\":{\"sequence\":\(index + 1),\"contentDigest\":\"\(digest)\",\"accountID\":\"local\",\"trigger\":\"\(trigger)\",\"pending\":[]}".utf8))
        }
        fixture.append(Data("}}".utf8))
        try fixture.write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let newKey = String(repeating: "f", count: 64)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: newKey, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id))
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        #expect(try reopened.eventReceipt(key: newKey)?.pending == [target])
        let firstKey = String(format: "%064x", 0)
        if ProcessInfo.processInfo.environment["FILICON_RECEIPT_BENCHMARK"] == "1" {
            let start = ContinuousClock.now
            for index in [0, 49_999, 99_487] {
                #expect(try reopened.eventReceipt(key: String(format: "%064x", index)) != nil)
            }
            #expect(try reopened.eventReceipt(key: String(format: "%064x", 200_000)) == nil)
            let elapsed = start.duration(to: .now).components
            var usage = rusage(); _ = getrusage(RUSAGE_SELF, &usage)
            print("Receipt benchmark: 99488 archived records, 4 lookups, seconds=\(Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18), peakRSSBytes=\(usage.ru_maxrss)")
        }
        #expect(try !reopened.enqueueEvent(key: firstKey, contentDigest: digest, accountID: "local", trigger: trigger,
                                           targets: [], owner: owner.id))
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try reopened.enqueueEvent(key: firstKey, contentDigest: String(repeating: "c", count: 64),
                                      accountID: "local", trigger: trigger, targets: [], owner: owner.id)
        }
    }

    @Test func interruptedArchiveWriteKeepsOldReceiptsAndCanBeRetried() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let keys = (0..<12).map { String(format: "%064x", $0) }
        func insert(_ index: Int, using store: AgentWorkflowRunPersistence) throws -> Bool {
            try store.enqueueEvent(key: keys[index], contentDigest: digest, accountID: "local", trigger: trigger,
                                   targets: [], owner: owner.id)
        }
        for index in 0..<4 { #expect(try insert(index, using: persistence)) }
        let beforeFirst = try Data(contentsOf: file)
        let firstFault = EventWriteFault()
        let interrupted = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
            afterArchiveWrite: { try firstFault.afterWrite() })
        #expect(throws: (any Error).self) { try insert(4, using: interrupted) }
        #expect(try Data(contentsOf: file) == beforeFirst)
        #expect(try !insert(0, using: persistence))
        #expect(try insert(4, using: persistence))
        #expect(try insert(5, using: persistence))
        let beforeSecond = try Data(contentsOf: file)
        let secondFault = EventWriteFault()
        let interruptedAgain = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
            afterArchiveWrite: { try secondFault.afterWrite() })
        #expect(throws: (any Error).self) { try insert(6, using: interruptedAgain) }
        #expect(try Data(contentsOf: file) == beforeSecond)
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        for index in 0..<6 { #expect(try !insert(index, using: reopened)) }
        #expect(try insert(6, using: reopened))
        for index in 0...6 { #expect(try !insert(index, using: reopened)) }
    }

    @Test(arguments: ["corrupt", "truncate", "missing", "symlink", "hardlink", "directory-symlink", "directory-permissions"])
    func damagedReceiptArchivesRejectEventsWithoutLosingTheJournal(mode: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let keys = (0..<6).map { String(format: "%064x", $0) }
        for key in keys.prefix(5) {
            #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                                 targets: [], owner: owner.id))
        }
        let before = try Data(contentsOf: file)
        let document = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: before)
        let manifest = try #require(document.receiptArchive)
        let archive = root.appending(path: AgentWorkflowReceiptArchive.directoryName(store: file, id: manifest.id)).appending(path: "00")
        switch mode {
        case "corrupt":
            var data = try Data(contentsOf: archive); data[0] ^= 1; try data.write(to: archive)
        case "truncate":
            var data = try Data(contentsOf: archive); data.removeLast(); try data.write(to: archive)
        case "missing": try FileManager.default.removeItem(at: archive)
        case "symlink":
            let target = root.appending(path: "substitute")
            try Data(contentsOf: archive).write(to: target)
            try FileManager.default.removeItem(at: archive)
            try FileManager.default.createSymbolicLink(at: archive, withDestinationURL: target)
        case "hardlink":
            try FileManager.default.linkItem(at: archive, to: root.appending(path: "hardlink"))
        case "directory-symlink":
            let directory = archive.deletingLastPathComponent(), target = root.appending(path: "moved-archive")
            try FileManager.default.moveItem(at: directory, to: target)
            try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: target)
        case "directory-permissions":
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: archive.deletingLastPathComponent().path)
        default: Issue.record("Unexpected corruption mode")
        }
        #expect(throws: (any Error).self) { try persistence.eventReceipt(key: keys[0]) }
        #expect(throws: (any Error).self) {
            try persistence.enqueueEvent(key: keys[5], contentDigest: digest, accountID: "local", trigger: trigger,
                                         targets: [], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func archivedReceiptCanStillRetireAnUncertainAdmission() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let keys = (0..<5).map { String(format: "%064x", $0) }
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: keys[0], contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id))
        _ = try #require(try persistence.admitEvent(key: keys[0], target: target, owner: owner.id, minimumGeneration: 0))
        for key in keys.dropFirst() {
            #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                                 targets: [], owner: owner.id))
        }
        let document = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect(document.events?[keys[0]] == nil)
        let runs = try persistence.retireEvent(key: keys[0], target: target, owner: owner.id, cancelled: true)
        #expect(runs.first(where: { $0.id == target.runID })?.status == .cancelled)
        #expect(try !persistence.enqueueEvent(key: keys[0], contentDigest: digest, accountID: "local", trigger: trigger,
                                              targets: [target], owner: owner.id))
    }

    @Test func competingInstancesArchiveAndAdmitTheSameEventOnce() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let initial = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                  archiveSegmentBytes: 768)
        let keys = (0..<7).map { String(format: "%064x", $0) }
        for key in keys.prefix(6) {
            #expect(try initial.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [], owner: owner.id))
        }
        let testDigest = digest, testTrigger = trigger, sharedKey = keys[6]
        let results = try await withThrowingTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let independent = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                                   archiveSegmentBytes: 768)
                    let lease = try AgentWorkflowRunLease(store: file)
                    return try independent.enqueueEvent(key: sharedKey, contentDigest: testDigest, accountID: "local",
                                                        trigger: testTrigger, targets: [], owner: lease.id)
                }
            }
            var values: [Bool] = []
            for try await value in group { values.append(value) }
            return values
        }
        #expect(results.filter { $0 }.count == 1)
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4,
                                                  archiveSegmentBytes: 768)
        let persisted = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect(persisted.receiptArchive?.segments?["00"]?.isEmpty == false)
        for key in keys {
            #expect(try !reopened.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                              targets: [], owner: owner.id))
        }
    }

    @Test func archivalPreservesPendingTargetsAndCommittedButReportedFailedWrites() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), owner = try AgentWorkflowRunLease(store: file)
        let initial = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        let keys = (0..<5).map { String(format: "%064x", $0) }
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try initial.enqueueEvent(key: keys[0], contentDigest: digest, accountID: "local", trigger: trigger,
                                        targets: [target], owner: owner.id))
        for key in keys[1..<4] {
            #expect(try initial.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [], owner: owner.id))
        }
        let fault = EventWriteFault()
        let uncertain = AgentWorkflowRunPersistence(url: file, fileManager: .default,
            afterWrite: { try fault.afterWrite() }, archiveThreshold: 4)
        #expect(throws: (any Error).self) {
            try uncertain.enqueueEvent(key: keys[4], contentDigest: digest, accountID: "local", trigger: trigger,
                                       targets: [], owner: owner.id)
        }
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default, archiveThreshold: 4)
        #expect(try reopened.eventReceipt(key: keys[0])?.pending == [target])
        #expect(try !reopened.enqueueEvent(key: keys[4], contentDigest: digest, accountID: "local", trigger: trigger,
                                           targets: [], owner: owner.id))
        let admitted = try #require(try reopened.admitEvent(key: keys[0], target: target, owner: owner.id, minimumGeneration: 0))
        #expect(admitted.0.id == target.runID)
        for key in keys {
            #expect(try !reopened.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                              targets: [], owner: owner.id))
        }
    }

    @Test func distributedReceiptsSurviveArchivalAndReopen() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "runs.json")
        var fixture = Data("{\"schemaVersion\":3,\"runs\":[],\"eventSequence\":1024,\"events\":{".utf8)
        let keys = (0..<1_024).map { String(format: "%02x%062x", $0 % 256, $0) }
        for index in keys.indices {
            if index > 0 { fixture.append(44) }
            fixture.append(Data("\"\(keys[index])\":{\"sequence\":\(index + 1),\"contentDigest\":\"\(digest)\",\"accountID\":\"local\",\"trigger\":\"\(trigger)\",\"pending\":[]}".utf8))
        }
        fixture.append(Data("}}".utf8)); try fixture.write(to: file)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let next = String(repeating: "f", count: 64)
        #expect(try persistence.enqueueEvent(key: next, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [], owner: owner.id))
        let document = try JSONDecoder().decode(AgentWorkflowRunDocument.self, from: Data(contentsOf: file))
        #expect(document.receiptArchive?.shards.count == 256)
        let reopened = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        for index in [0, 1, 127, 255, 256, 511, 512, 1_023] {
            #expect(try !reopened.enqueueEvent(key: keys[index], contentDigest: digest, accountID: "local", trigger: trigger,
                                              targets: [], owner: owner.id))
        }
    }

    @Test func receiptCannotWriteAnUnreadableHistory() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let initial = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        #expect(try initial.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                         targets: [], owner: owner.id))
        let before = try Data(contentsOf: file)
        let bounded = AgentWorkflowRunPersistence(url: file, fileManager: .default, maximumBytes: before.count + 10)
        #expect(throws: AgentWorkflowError.boundsExceeded("persistence file")) {
            try bounded.enqueueEvent(key: String(repeating: "c", count: 64), contentDigest: digest, accountID: "local",
                                     trigger: trigger, targets: [], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == before)
        #expect(try bounded.eventReceipt(key: key) != nil)
        let expanded = AgentWorkflowRunPersistence(url: file, fileManager: .default, maximumBytes: before.count + 1_000)
        let secondKey = String(repeating: "c", count: 64)
        #expect(try expanded.enqueueEvent(key: secondKey, contentDigest: digest, accountID: "local", trigger: trigger,
                                          targets: [], owner: owner.id))
        #expect(try expanded.eventReceipt(key: secondKey) != nil)
    }

    @Test func eventsForTheSameWorkflowAreAdmittedInReceiptOrder() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let keys = ["a", "b", "c", "d"].map { String(repeating: $0, count: 64) }
        let targets = (0..<4).map { index in
            AgentWorkflowPendingEventTarget(workflowID: index == 3 ? "other" : "fixture", runID: UUID(), bindingID: nil)
        }
        for index in keys.indices {
            #expect(try persistence.enqueueEvent(key: keys[index], contentDigest: digest, accountID: "local", trigger: trigger,
                                                 targets: [targets[index]], owner: owner.id))
        }
        #expect(try persistence.admitEvent(key: keys[1], target: targets[1], owner: owner.id, minimumGeneration: 0) == nil)
        let independent = try #require(try persistence.admitEvent(key: keys[3], target: targets[3], owner: owner.id, minimumGeneration: 0))
        #expect(independent.0.workflowID == "other")
        let first = try #require(try persistence.admitEvent(key: keys[0], target: targets[0], owner: owner.id, minimumGeneration: 0))
        #expect(try persistence.admitEvent(key: keys[1], target: targets[1], owner: owner.id, minimumGeneration: 0) == nil)
        var finished = first.0
        finished.status = .succeeded; finished.finishedAt = .now
        _ = try persistence.finish(finished, owner: owner.id, admitted: true)
        #expect(try persistence.admitEvent(key: keys[2], target: targets[2], owner: owner.id, minimumGeneration: 0) == nil)
        let second = try #require(try persistence.admitEvent(key: keys[1], target: targets[1], owner: owner.id, minimumGeneration: 0))
        #expect(second.0.id == targets[1].runID)
    }

    @Test func duplicatePendingRunIDCannotCorruptTheJournal() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id))
        let before = try Data(contentsOf: file)
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try persistence.enqueueEvent(key: String(repeating: "c", count: 64), contentDigest: digest, accountID: "local",
                                         trigger: trigger, targets: [target], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == before)
        #expect(try persistence.eventReceipt(key: key)?.pending == [target])
    }

    @Test func recoveryMetadataIsAtomicVersionedAndRejectedByLegacySchema() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), definitions = root.appending(path: "workflows.json")
        let library = try AgentWorkflowStore(persistenceURL: definitions)
        _ = try await library.create(.init(id: "fixture", name: "Fixture", steps: [.prompt("private workflow prompt")]))
        let definition = try #require(try await library.verifiedSnapshot().definitionLease).recoveryIdentity()
        let metadata = AgentWorkflowEventRecoveryMetadata(definition: definition, source: Data("synthetic-source".utf8))
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id, recovery: metadata))
        let bytes = try Data(contentsOf: file)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private workflow prompt"))
        var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == 6)
        #expect(try persistence.eventReceipt(key: key)?.recovery == metadata)
        json["schemaVersion"] = 5
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        #expect(throws: AgentWorkflowError.malformed("workflow recovery metadata")) {
            try persistence.eventReceipt(key: key)
        }
        var events = try #require(json["events"] as? [String: Any])
        var receipt = try #require(events[key] as? [String: Any])
        receipt["recovery"] = NSNull()
        events[key] = receipt; json["events"] = events
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        #expect(throws: AgentWorkflowError.malformed("workflow recovery metadata")) {
            try persistence.eventReceipt(key: key)
        }
        try bytes.write(to: file)
        _ = try persistence.retireEvent(key: key, target: target, owner: owner.id, cancelled: true)
        let retired = try #require(try persistence.eventReceipt(key: key))
        #expect(retired.pending.isEmpty && retired.recovery == nil)
        let clean = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(clean["schemaVersion"] as? Int == 5)
    }

    @Test func onlyOneLiveOwnerCanClaimAnUnstartedRecoverableEvent() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await definitions.create(.init(id: "fixture", name: "Fixture", steps: [.prompt("run")]))
        let definition = try #require(try await definitions.verifiedSnapshot().definitionLease).recoveryIdentity()
        let metadata = AgentWorkflowEventRecoveryMetadata(definition: definition, source: Data("synthetic-source".utf8))
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: try #require(old).id, recovery: metadata))
        #expect(try persistence.recoverableEvents(accountID: "local").isEmpty)
        old = nil
        #expect(try persistence.snapshot().isEmpty)
        #expect(try persistence.recoverableEvents(accountID: "other").isEmpty)
        let expected = try #require(try persistence.recoverableEvents(accountID: "local").first?.receipt)
        let one = try AgentWorkflowRunLease(store: file), two = try AgentWorkflowRunLease(store: file)
        var altered = expected; altered.contentDigest = String(repeating: "c", count: 64)
        #expect(try !persistence.claimRecoverableEvent(key: key, expected: altered, accountID: "local", owner: one))
        async let first = Task.detached {
            let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
            return try store.claimRecoverableEvent(key: key, expected: expected, accountID: "local", owner: one)
        }.value
        async let second = Task.detached {
            let store = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
            return try store.claimRecoverableEvent(key: key, expected: expected, accountID: "local", owner: two)
        }.value
        let (wonFirst, wonSecond) = try await (first, second)
        #expect(wonFirst != wonSecond)
        let winner = wonFirst ? one : two, loser = wonFirst ? two : one
        #expect(try persistence.recoverableEvents(accountID: "local").isEmpty)
        #expect(try persistence.eventReceipt(key: key)?.owner == winner.id)
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try persistence.admitEvent(key: key, target: target, owner: loser.id, minimumGeneration: 0)
        }
        let admitted = try #require(try persistence.admitEvent(key: key, target: target, owner: winner.id, minimumGeneration: 0))
        #expect(admitted.0.id == target.runID && admitted.0.status == .running)
        #expect(try persistence.eventReceipt(key: key)?.pending.isEmpty == true)
    }

    @Test(.timeLimit(.minutes(1))) func recoverableEventWaitsForTheRealOwnerProcessToExit() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await definitions.create(.init(id: "fixture", name: "Fixture", steps: [.prompt("run")]))
        let definition = try #require(try await definitions.verifiedSnapshot().definitionLease).recoveryIdentity()
        let metadata = AgentWorkflowEventRecoveryMetadata(definition: definition, source: Data("synthetic-source".utf8))
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: try #require(old).id, recovery: metadata))
        let externalOwner = UUID(), ownerFile = root.appending(path: ".runs.json.owners/\(externalOwner.uuidString).lock")
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        """, ownerFile.path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        var poller = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
        try #require(Darwin.poll(&poller, 1, 5_000) > 0)
        #expect(try output.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
        try AgentWorkflowSafePersistence.withStoreLock(file, fileManager: .default) {
            var document = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var events = try #require(document["events"] as? [String: Any])
            var receipt = try #require(events[key] as? [String: Any])
            receipt["owner"] = externalOwner.uuidString
            events[key] = receipt; document["events"] = events
            try JSONSerialization.data(withJSONObject: document).write(to: file, options: .atomic)
        }
        old = nil
        #expect(try persistence.recoverableEvents(accountID: "local").isEmpty)
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!process.isRunning)
        let candidate = try #require(try persistence.recoverableEvents(accountID: "local").first)
        let replacement = try AgentWorkflowRunLease(store: file)
        #expect(try persistence.claimRecoverableEvent(key: candidate.key, expected: candidate.receipt,
                                                       accountID: "local", owner: replacement))
        #expect(try persistence.eventReceipt(key: key)?.owner == replacement.id)
    }

    @Test func anAlreadyStartedRunIsNeverReturnedForRecovery() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await definitions.create(.init(id: "fixture", name: "Fixture", steps: [.prompt("run")]))
        let definition = try #require(try await definitions.verifiedSnapshot().definitionLease).recoveryIdentity()
        let metadata = AgentWorkflowEventRecoveryMetadata(definition: definition, source: Data("synthetic-source".utf8))
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: try #require(old).id, recovery: metadata))
        let originalOwnerID = try #require(old).id
        let admitted = try #require(try persistence.admitEvent(key: key, target: target,
                                                               owner: originalOwnerID, minimumGeneration: 0))
        #expect(admitted.0.status == .running)
        old = nil
        let recovered = try #require(try persistence.snapshot().first { $0.id == target.runID })
        #expect(recovered.status == .failed && recovered.failure == "Interrupted by app restart.")
        #expect(try persistence.recoverableEvents(accountID: "local").isEmpty)
        #expect(try persistence.eventReceipt(key: key)?.pending.isEmpty == true)
    }

    @Test(arguments: ["unchanged", "source-io", "claim-write-error", "session-revoked", "lease-io"])
    func runtimeAdoptsTheOriginalRunAndRevalidatesBeforeAdmission(_ scenario: String) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let workflow = try await definitions.create(.init(id: "fixture", name: "Fixture", trigger: .event(trigger), steps: [.prompt("run")]))
        let snapshot = try await definitions.verifiedSnapshot()
        let definition = try #require(snapshot.definitionLease)
        let accountRevision = UUID()
        let metadata = try AgentWorkflowEventRecoveryMetadata(definition: definition.recoveryIdentity(),
            source: Data("fixture".utf8), accountRevision: accountRevision)
        let session = WorkflowSessionRecoveryIdentity(workflowID: workflow.id, bindingID: nil, revision: UUID())
        let pending = AgentWorkflowPendingEventTarget(workflowID: workflow.id, runID: UUID(), bindingID: nil, recoverySession: session)
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let oldID = try #require(old).id
        let inserted = try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                                    targets: [pending], owner: oldID, recovery: metadata)
        try #require(inserted)
        let counter = DurableEventCounter(), fault = EventWriteFault(), revoked = AdmitOnceRecoveryFence()
        let leaseFault = RecoveryLeaseReadFault()
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file, preserveRecoverableEvents: true,
            afterHistoryWrite: { if scenario == "claim-write-error" { try fault.afterWrite() } })
        let lease = try AgentWorkflowExecutionScope().capture().inheriting(.init { try leaseFault.commit($0) })
        #expect(try await runtime.recoverableEvents(accountID: "local", executionLease: lease).isEmpty)
        old = nil
        #expect(try await runtime.recoverableEvents(accountID: "another", executionLease: lease).isEmpty)
        let candidates = try await runtime.recoverableEvents(accountID: "local", executionLease: lease)
        let candidate = try #require(candidates.first)
        let target = AgentWorkflowVerifiedEventTarget(workflow: workflow, lease: lease, session: .none, recoverySession: session)
        await #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try await runtime.adoptRecoverableEvent(candidate, accountID: "local", targets: [target],
                library: snapshot.workflows, executionLease: lease, definitionLease: definition,
                sourceFence: .init { _ in Issue.record("Changed account reached the source fence") },
                accountRevision: UUID(), commitSessions: { _, write in try write() })
        }
        if scenario == "source-io" {
            await #expect(throws: CocoaError.self) {
                try await runtime.adoptRecoverableEvent(candidate, accountID: "local", targets: [target],
                    library: snapshot.workflows, executionLease: lease, definitionLease: definition,
                    sourceFence: .init { _ in throw CocoaError(.fileReadUnknown) },
                    accountRevision: accountRevision,
                    commitSessions: { _, write in try write() })
            }
            #expect(try persistence.eventReceipt(key: key)?.owner == oldID)
            #expect(await counter.runs.isEmpty)
        }
        let adopted = try await runtime.adoptRecoverableEvent(candidate, accountID: "local", targets: [target],
            library: snapshot.workflows, executionLease: lease, definitionLease: definition,
            sourceFence: .init { try $0() }, accountRevision: accountRevision, commitSessions: { identities, write in
                guard identities == [session] else { throw AgentWorkflowError.concurrentUpdate }
                if scenario == "session-revoked" { try revoked.commit(write) } else { try write() }
                if scenario == "lease-io" { leaseFault.failNextTwoReadsOnce() }
            })
        try #require(adopted)
        let deadline = ContinuousClock.now + .seconds(5)
        while await !runtime.runs().contains(where: { $0.id == pending.runID && $0.status.isTerminal }),
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let run = try #require(await runtime.runs().first)
        #expect(run.id == pending.runID)
        #expect(run.status == (scenario == "session-revoked" ? .cancelled : .succeeded))
        #expect(await counter.runs == (scenario == "session-revoked" ? [] : [pending.runID]))
        #expect(try persistence.eventReceipt(key: key)?.pending.isEmpty == true)
        #expect(try await runtime.hasVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger, executionLease: lease))
    }

    @Test func retiringOneAbandonedTargetPreservesItsSiblingAndTheStartedRun() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        for id in ["started", "invalid", "survivor"] {
            _ = try await definitions.create(.init(id: id, name: id, trigger: .event(trigger), steps: [.prompt("run")]))
        }
        let snapshot = try await definitions.verifiedSnapshot()
        let definition = try #require(snapshot.definitionLease)
        let metadata = try AgentWorkflowEventRecoveryMetadata(definition: definition.recoveryIdentity(), source: Data("fixture".utf8))
        let pending = snapshot.workflows.map { workflow in
            AgentWorkflowPendingEventTarget(workflowID: workflow.id, runID: UUID(), bindingID: nil,
                recoverySession: .init(workflowID: workflow.id, bindingID: nil, revision: UUID()))
        }
        let started = try #require(pending.first { $0.workflowID == "started" })
        let invalid = try #require(pending.first { $0.workflowID == "invalid" })
        let survivor = try #require(pending.first { $0.workflowID == "survivor" })
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let oldID = try #require(old).id
        let inserted = try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                                    targets: pending, owner: oldID, recovery: metadata)
        try #require(inserted)
        let begun = try persistence.admitEvent(key: key, target: started, owner: oldID, minimumGeneration: 0)
        #expect(begun?.0.id == started.runID)
        old = nil
        let counter = DurableEventCounter()
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: file, preserveRecoverableEvents: true)
        let lease = try AgentWorkflowExecutionScope().capture()
        let initial = try await runtime.recoverableEvents(accountID: "local", executionLease: lease)
        let candidate = try #require(initial.first)
        #expect(candidate.targets.map(\.runID) == [invalid.runID, survivor.runID])
        try #require(try await runtime.retireRecoverableTargets(candidate, runIDs: [invalid.runID], accountID: "local", executionLease: lease))
        #expect(try await !runtime.retireRecoverableTargets(candidate, runIDs: [survivor.runID], accountID: "local", executionLease: lease))
        let remaining = try await runtime.recoverableEvents(accountID: "local", executionLease: lease)
        #expect(remaining.first?.targets.map(\.runID) == [survivor.runID])
        let history = await runtime.runs()
        #expect(history.first { $0.id == started.runID }?.status == .failed)
        #expect(history.first { $0.id == invalid.runID }?.status == .cancelled)
        #expect(await counter.runs.isEmpty)
    }

    @Test func uncertainClaimDoesNotAllowASecondOwnerToReplay() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json")
        let definitions = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        _ = try await definitions.create(.init(id: "fixture", name: "Fixture", steps: [.prompt("run")]))
        let definition = try #require(try await definitions.verifiedSnapshot().definitionLease).recoveryIdentity()
        let metadata = AgentWorkflowEventRecoveryMetadata(definition: definition, source: Data("synthetic-source".utf8))
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default, preserveRecoverablePending: true)
        var old: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: try #require(old).id, recovery: metadata))
        old = nil
        let expected = try #require(try persistence.recoverableEvents(accountID: "local").first?.receipt)
        let one = try AgentWorkflowRunLease(store: file), two = try AgentWorkflowRunLease(store: file)
        let fault = EventWriteFault()
        let failing = AgentWorkflowRunPersistence(url: file, fileManager: .default,
            afterWrite: { try fault.afterWrite() }, preserveRecoverablePending: true)
        #expect(throws: (any Error).self) {
            try failing.claimRecoverableEvent(key: key, expected: expected, accountID: "local", owner: one)
        }
        let actual = try #require(try persistence.eventReceipt(key: key))
        #expect(actual.owner == one.id && actual.pending == expected.pending && actual.recovery == metadata)
        #expect(try !persistence.claimRecoverableEvent(key: key, expected: expected, accountID: "local", owner: two))
        #expect(try persistence.admitEvent(key: key, target: target, owner: one.id, minimumGeneration: 0)?.0.id == target.runID)
    }

    @Test func ownerExitRecordsUnstartedWorkAndRetainsTheReceipt() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        var owner: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: try #require(owner).id))
        owner = nil
        let runtime = try AgentWorkflowRuntime(executor: DurableEventCounter(), historyURL: file)
        let recovered = try #require(await runtime.runs().first)
        #expect(recovered.id == target.runID && recovered.status == .failed)
        #expect(recovered.failure == "Event work was interrupted before it started.")
        let replacement = try AgentWorkflowRunLease(store: file)
        #expect(try !persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                              targets: [target], owner: replacement.id))
        #expect(try persistence.eventReceipt(key: key)?.pending.isEmpty == true)
    }

    @Test func admittedEventCanBeRetiredAfterAnUncertainWrite() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        let target = AgentWorkflowPendingEventTarget(workflowID: "fixture", runID: UUID(), bindingID: nil)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [target], owner: owner.id))
        let admitted = try #require(try persistence.admitEvent(key: key, target: target, owner: owner.id, minimumGeneration: 0))
        #expect(admitted.0.status == .running)
        let retired = try persistence.retireEvent(key: key, target: target, owner: owner.id, cancelled: true)
        #expect(retired.first?.status == .cancelled && retired.first?.id == target.runID)
        let bytes = try Data(contentsOf: file)
        let repeated = try persistence.retireEvent(key: key, target: target, owner: owner.id, cancelled: true)
        #expect(repeated.map(\.id) == retired.map(\.id) && repeated.map(\.status) == retired.map(\.status))
        #expect(repeated.first?.failure == retired.first?.failure)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func conflictingIdentityFailsClosedAndPreservesReceipt() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        let owner = try AgentWorkflowRunLease(store: file)
        #expect(try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                                             targets: [], owner: owner.id))
        let before = try Data(contentsOf: file)
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try persistence.enqueueEvent(key: key, contentDigest: String(repeating: "c", count: 64), accountID: "local",
                                         trigger: trigger, targets: [], owner: owner.id)
        }
        #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try persistence.enqueueEvent(key: key, contentDigest: digest, accountID: "another",
                                         trigger: trigger, targets: [], owner: owner.id)
        }
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func committedEventWithReportedWriteErrorIsExecutedOnce() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let workflow = try await store.create(.init(id: "fixture", name: "Fixture", trigger: .event(trigger), steps: [.prompt("run")]))
        let snapshot = try await store.verifiedSnapshot(), definition = try #require(snapshot.definitionLease)
        let counter = DurableEventCounter(), fault = EventWriteFault()
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: root.appending(path: "runs.json"),
                                               afterHistoryWrite: { try fault.afterWrite() })
        let lease = try AgentWorkflowExecutionScope().capture()
        let target = AgentWorkflowVerifiedEventTarget(workflow: workflow, lease: lease, session: .none)
        #expect(try await runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
            targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition))
        let deadline = ContinuousClock.now + .seconds(3)
        while await counter.runs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await counter.runs.count == 1)
        #expect(try await !runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
            targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition))
        #expect(await counter.runs.count == 1)
    }

    @Test func revokedSourceCannotCommitAWorkflowEvent() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let workflow = try await store.create(.init(id: "fixture", name: "Fixture", trigger: .event(trigger), steps: [.prompt("run")]))
        let snapshot = try await store.verifiedSnapshot(), definition = try #require(snapshot.definitionLease)
        let counter = DurableEventCounter()
        let runtime = try AgentWorkflowRuntime(executor: counter, historyURL: root.appending(path: "runs.json"))
        let lease = try AgentWorkflowExecutionScope().capture()
        let target = AgentWorkflowVerifiedEventTarget(workflow: workflow, lease: lease, session: .none)
        let revoked = AgentWorkflowEventCommitFence { _ in throw CancellationError() }
        await #expect(throws: AgentWorkflowError.persistenceUnsafe) {
            try await runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition,
                recoverySource: Data("synthetic-source".utf8))
        }
        await #expect(throws: CancellationError.self) {
            try await runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition,
                sourceFence: revoked, recoverySource: Data("synthetic-source".utf8))
        }
        await #expect(throws: CancellationError.self) {
            try await runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
                targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition, sourceFence: revoked)
        }
        #expect(await counter.runs.isEmpty)
        #expect(await runtime.runs().isEmpty)
        #expect(try await runtime.enqueueVerifiedEvent(key: key, contentDigest: digest, accountID: "local", trigger: trigger,
            targets: [target], library: snapshot.workflows, executionLease: lease, definitionLease: definition))
        let deadline = ContinuousClock.now + .seconds(3)
        while await counter.runs.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await counter.runs.count == 1)
    }
}
