import Darwin
import Foundation
import Testing
import FiliconAppServices

private enum InjectedQuotaCrash: Error { case crash }

private final class QuotaOneShotFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: StorageQuotaFaultPoint?
    func arm(_ point: StorageQuotaFaultPoint = .afterTemporaryWriteBeforeRename) {
        lock.lock(); defer { lock.unlock() }; armed = point
    }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        lock.lock(); defer { lock.unlock() }
        if armed == point {
            armed = nil
            throw InjectedQuotaCrash.crash
        }
    }
}

private func waitForQuotaSignal(_ signal: DispatchSemaphore, seconds: Double) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: signal.wait(timeout: .now() + seconds) == .success)
        }
    }
}

private func waitForQuotaOwnerExit(_ pid: Int32) async -> Bool {
    for _ in 0..<500 {
        if kill(pid, 0) != 0 && errno == ESRCH { return true }
        do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
    }
    return false
}

@Suite("App-wide storage quota")
struct StorageQuotaTests {
    @Test func shrinkingWriteDoesNotFreeCommittedBytesBeforeCommit() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10)
        let writer = try StorageQuotaLedger(rootURL: root, configuration: config)
        let original = StorageQuotaRecord(scope: "files", key: "existing", byteCount: 7, generation: 1)
        let first = try await writer.reserve(original)
        _ = try await writer.commit(first.id)
        let smaller = StorageQuotaRecord(scope: "files", key: "existing", byteCount: 1, generation: 2)
        let pending = try await writer.reserve(smaller)
        let concurrent = try StorageQuotaLedger(rootURL: root, configuration: config)
        #expect(try await concurrent.currentUsage().projectedBytes == 7)
        let other = StorageQuotaRecord(scope: "files", key: "another", byteCount: 4, generation: 1)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 11)) {
            _ = try await concurrent.reserve(other)
        }
        _ = try await writer.commit(pending.id)
        #expect(try await concurrent.currentUsage().projectedBytes == 1)
        let admitted = try await concurrent.reserve(other)
        _ = try await concurrent.commit(admitted.id)
        #expect(try await writer.currentUsage().committedBytes == 5)
    }

    @Test func replacingDistinctContentChargesBothUntilCommit() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        let original = StorageQuotaRecord(scope: "files", key: "existing", byteCount: 7, contentID: "old", generation: 1)
        let first = try await ledger.reserve(original)
        _ = try await ledger.commit(first.id)
        let replacement = StorageQuotaRecord(scope: "files", key: "existing", byteCount: 1, contentID: "new", generation: 2)
        let pending = try await ledger.reserve(replacement)
        #expect(try await ledger.currentUsage().projectedBytes == 8)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 11)) {
            _ = try await ledger.reserve(.init(scope: "files", key: "other", byteCount: 3, generation: 1))
        }
        _ = try await ledger.commit(pending.id)
        #expect(try await ledger.currentUsage().committedBytes == 1)
    }

    @Test func quarantineTransferSurvivesReopenAndExcludesConcurrentMutations() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: config)
        let key = String(repeating: "a", count: 64)
        let source = StorageQuotaRecord(scope: "quarantined-attachment-blob", key: key, byteCount: 10, generation: 1)
        let initial = try await ledger.reserve(source)
        _ = try await ledger.commit(initial.id)
        let target = StorageQuotaRecord(scope: "attachment-blob", key: key, byteCount: 10, generation: 1)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 20)) { _ = try await ledger.reserve(target) }
        let transfer = try await ledger.reserve(target, reusingQuarantinedAttachment: true)
        let second = try StorageQuotaLedger(rootURL: root, configuration: config)
        #expect(try await second.currentUsage().projectedBytes == 10)
        #expect(try await second.currentRecord(scope: source.scope, key: key) == source)
        await #expect(throws: StorageQuotaError.reservationConflict) { try await second.remove(scope: source.scope, key: key) }
        await #expect(throws: StorageQuotaError.reservationConflict) {
            _ = try await second.reserve(.init(scope: source.scope, key: key, byteCount: 10, generation: 2))
        }
        await #expect(throws: StorageQuotaError.reservationConflict) { _ = try await second.reserve(target, reusingQuarantinedAttachment: true) }
        await #expect(throws: StorageQuotaError.pendingReservations) { _ = try await second.beginReconciliationScan() }
        _ = try await second.commit(transfer.id)
        #expect(try await ledger.currentRecord(scope: source.scope, key: key) == nil)
        #expect(try await ledger.currentRecord(scope: target.scope, key: key) == target)
        #expect(try await ledger.currentUsage().committedBytes == 10)
        #expect(try await ledger.commit(transfer.id) == target)
    }

    @Test(arguments: [false, true])
    func expiredTransferFromDeadProcessReconcilesEitherPhysicalLocation(moved: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_600)
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10, reservationLifetime: 5)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: config, clock: { start })
        let key = String(repeating: "d", count: 64)
        let source = StorageQuotaRecord(scope: "quarantined-attachment-blob", key: key, byteCount: 10, generation: 1)
        let target = StorageQuotaRecord(scope: "attachment-blob", key: key, byteCount: 10, generation: 1)
        let initial = try await ledger.reserve(source)
        _ = try await ledger.commit(initial.id)
        let pending = try await ledger.reserve(target, reusingQuarantinedAttachment: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let file = root.appending(path: "storage-quota-v1.json")
        let json = try String(contentsOf: file, encoding: .utf8)
        let original = "\"ownerProcessID\":\(getpid())"
        try #require(json.contains(original))
        try Data(json.replacingOccurrences(of: original, with: "\"ownerProcessID\":\(process.processIdentifier)").utf8)
            .write(to: file, options: .atomic)
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: config, clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.pendingReservations) { _ = try await reopened.beginReconciliationScan() }
        #expect(try await reopened.currentUsage().projectedBytes == 10)
        process.terminate()
        try #require(await waitForQuotaOwnerExit(process.processIdentifier))
        let fence = try await reopened.beginReconciliationScan()
        #expect(try await reopened.currentRecord(scope: source.scope, key: key) == source)
        #expect(try await reopened.currentUsage().projectedBytes == 10)
        _ = try await reopened.reconcile(authoritativeRecords: [moved ? target : source], fence: fence)
        #expect(try await reopened.currentUsage().committedBytes == 10)
        #expect(try await reopened.currentRecord(scope: moved ? target.scope : source.scope, key: key) == (moved ? target : source))
        await #expect(throws: StorageQuotaError.missingReservation(pending.id)) { _ = try await reopened.commit(pending.id) }
    }

    @Test func releasedQuarantineTransferLeavesOriginalChargeAndRejectsInvalidTransfers() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: config)
        let key = String(repeating: "b", count: 64)
        let source = StorageQuotaRecord(scope: "quarantined-attachment-blob", key: key, byteCount: 10, generation: 3)
        let initial = try await ledger.reserve(source)
        _ = try await ledger.commit(initial.id)
        let target = StorageQuotaRecord(scope: "attachment-blob", key: key, byteCount: 10, generation: 1)
        let transfer = try await ledger.reserve(target, reusingQuarantinedAttachment: true)
        try await ledger.release(transfer.id)
        #expect(try await ledger.currentRecord(scope: source.scope, key: key) == source)
        #expect(try await ledger.currentRecord(scope: target.scope, key: key) == nil)
        #expect(try await ledger.currentUsage().projectedBytes == 10)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 19)) {
            _ = try await ledger.reserve(.init(scope: target.scope, key: key, byteCount: 9, generation: 1), reusingQuarantinedAttachment: true)
        }
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 20)) {
            _ = try await ledger.reserve(.init(scope: "other-blob", key: key, byteCount: 10, generation: 1), reusingQuarantinedAttachment: true)
        }
    }

    @Test(arguments: ["reserve-before", "reserve-after", "commit-before", "commit-after"])
    func quarantineTransferRecoversFromPersistenceFaults(mode: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = QuotaOneShotFault()
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: config, faultInjector: { try fault.inject($0) })
        let key = String(repeating: "c", count: 64), token = UUID()
        let source = StorageQuotaRecord(scope: "quarantined-attachment-blob", key: key, byteCount: 10, generation: 1)
        let target = StorageQuotaRecord(scope: "attachment-blob", key: key, byteCount: 10, generation: 1)
        let initial = try await ledger.reserve(source)
        _ = try await ledger.commit(initial.id)
        if mode == "reserve-before" { fault.arm(.afterTemporaryWriteBeforeRename) }
        if mode == "reserve-after" { fault.arm(.afterReservationPersist) }
        if mode.hasPrefix("reserve") {
            await #expect(throws: InjectedQuotaCrash.self) {
                _ = try await ledger.reserve(target, token: token, reusingQuarantinedAttachment: true)
            }
            let reopened = try StorageQuotaLedger(rootURL: root, configuration: config)
            #expect(try await reopened.currentRecord(scope: source.scope, key: key) == source)
            #expect(try await reopened.currentUsage().projectedBytes == 10)
            #expect(try await reopened.currentUsage().reservationCount == (mode == "reserve-after" ? 1 : 0))
            let retried = try await reopened.reserve(target, token: token, reusingQuarantinedAttachment: true)
            _ = try await reopened.commit(retried.id)
            #expect(try await reopened.currentRecord(scope: target.scope, key: key) == target)
        } else {
            let transfer = try await ledger.reserve(target, token: token, reusingQuarantinedAttachment: true)
            fault.arm(mode == "commit-before" ? .afterTemporaryWriteBeforeRename : .afterCommitPersist)
            await #expect(throws: InjectedQuotaCrash.self) { _ = try await ledger.commit(transfer.id) }
            let reopened = try StorageQuotaLedger(rootURL: root, configuration: config)
            #expect(try await reopened.currentUsage().projectedBytes == 10)
            #expect(try await reopened.currentRecord(scope: source.scope, key: key) == (mode == "commit-before" ? source : nil))
            _ = try await reopened.commit(transfer.id)
            #expect(try await reopened.currentRecord(scope: source.scope, key: key) == nil)
            #expect(try await reopened.currentRecord(scope: target.scope, key: key) == target)
        }
    }

    @Test func enforcesEightMiBRecordAndTwoHundredFiftySixMiBTotalDefaults() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root)
        let tooLarge = StorageQuotaRecord(scope: "messages", key: "large", byteCount: 8 * 1_024 * 1_024 + 1, generation: 1)
        await #expect(throws: StorageQuotaError.recordTooLarge(limit: 8 * 1_024 * 1_024, requested: tooLarge.byteCount)) {
            _ = try await ledger.reserve(tooLarge)
        }
        let exact = StorageQuotaRecord(scope: "messages", key: "exact", byteCount: 8 * 1_024 * 1_024, generation: 1)
        _ = try await ledger.reserve(exact)
        for index in 0..<31 {
            _ = try await ledger.reserve(.init(scope: "messages", key: "fill-\(index)", byteCount: 8 * 1_024 * 1_024, generation: 1))
        }
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 256 * 1_024 * 1_024, projected: 264 * 1_024 * 1_024)) {
            _ = try await ledger.reserve(.init(scope: "messages", key: "over-total", byteCount: 8 * 1_024 * 1_024, generation: 1))
        }
    }

    @Test func casContentIsChargedOnceAcrossLogicalRecords() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 8, totalBytes: 8))
        let first = try await ledger.reserve(.init(scope: "attachments", key: "one", byteCount: 6, contentID: "sha256:same", generation: 1))
        _ = try await ledger.commit(first.id)
        let second = try await ledger.reserve(.init(scope: "attachments", key: "two", byteCount: 6, contentID: "sha256:same", generation: 1))
        _ = try await ledger.commit(second.id)
        let usage = await ledger.usage()
        #expect(usage.committedBytes == 6)
        #expect(usage.recordCount == 2)
        await #expect(throws: StorageQuotaError.contentSizeConflict("sha256:same")) {
            _ = try await ledger.reserve(.init(scope: "attachments", key: "three", byteCount: 7, contentID: "sha256:same", generation: 1))
        }
    }

    @Test func reservationsPreventConcurrentOvercommitAndReleaseCapacity() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 1, totalBytes: 5))
        let accepted = await withTaskGroup(of: StorageQuotaReservation?.self, returning: [StorageQuotaReservation].self) { group in
            for index in 0..<20 {
                group.addTask {
                    try? await ledger.reserve(.init(scope: "records", key: "\(index)", byteCount: 1, generation: 1))
                }
            }
            var result: [StorageQuotaReservation] = []
            for await reservation in group { if let reservation { result.append(reservation) } }
            return result
        }
        #expect(accepted.count == 5)
        let usage = await ledger.usage()
        #expect(usage.projectedBytes == 5)
        await #expect(throws: StorageQuotaError.self) {
            _ = try await ledger.reserve(.init(scope: "records", key: "overflow", byteCount: 1, generation: 1))
        }
        try await ledger.release(accepted[0].id)
        _ = try await ledger.reserve(.init(scope: "records", key: "replacement", byteCount: 1, generation: 1))
    }

    @Test func independentlyOpenedLedgersCannotOvercommitOrLoseReservations() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let configuration = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10)
        let first = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        let second = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        let record = StorageQuotaRecord(scope: "files", key: "first", byteCount: 7, generation: 1)
        let reservation = try await first.reserve(record)
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 14)) {
            _ = try await second.reserve(.init(scope: "files", key: "second", byteCount: 7, generation: 1))
        }
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        #expect(await reopened.usage().reservationCount == 1)
        #expect(await reopened.usage().projectedBytes == 7)
        #expect(try await second.commit(reservation.id) == record)
        let afterCommit = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        #expect(await afterCommit.record(scope: record.scope, key: record.key) == record)
    }

    @Test func staleAuthoritativeScanCannotRemoveAnotherInstancesNewRecord() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let scanner = try StorageQuotaLedger(rootURL: root)
        let writer = try StorageQuotaLedger(rootURL: root)
        let fence = try await scanner.beginReconciliationScan()
        let captured: [StorageQuotaRecord] = []
        let record = StorageQuotaRecord(scope: "files", key: "new", byteCount: 7, generation: 1)
        let reservation = try await writer.reserve(record)
        _ = try await writer.commit(reservation.id)
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: captured, fence: fence)
        }
        let reopened = try StorageQuotaLedger(rootURL: root)
        #expect(await reopened.record(scope: record.scope, key: record.key) == record)
    }

    @Test func scanFenceRejectsLiveReservationsForeignRootsAndReuse() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let otherRoot = try makeSandbox(); defer { try? FileManager.default.removeItem(at: otherRoot) }
        let scanner = try StorageQuotaLedger(rootURL: root)
        let writer = try StorageQuotaLedger(rootURL: root)
        let other = try StorageQuotaLedger(rootURL: otherRoot)
        let foreignFence = try await other.beginReconciliationScan()
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: [], fence: foreignFence)
        }
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: [])
        }
        let pending = try await writer.reserve(.init(scope: "files", key: "live", byteCount: 1, generation: 1))
        await #expect(throws: StorageQuotaError.pendingReservations) { _ = try await scanner.beginReconciliationScan() }
        #expect(try await scanner.currentUsage().reservationCount == 1)
        try await writer.release(pending.id)
        let oldFence = try await scanner.beginReconciliationScan()
        let transient = try await writer.reserve(.init(scope: "files", key: "transient", byteCount: 1, generation: 1))
        try await writer.release(transient.id)
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: [], fence: oldFence)
        }
        let fence = try await scanner.beginReconciliationScan()
        _ = try await scanner.reconcile(authoritativeRecords: [], fence: fence)
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: [], fence: fence)
        }
    }

    @Test func scanDoesNotExpireAReservationOwnedByTheStillRunningProcess() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_500)
        let configuration = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10, reservationLifetime: 5)
        let writer = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start })
        let record = StorageQuotaRecord(scope: "files", key: "long-write", byteCount: 7, generation: 1)
        let pending = try await writer.reserve(record)
        let scanner = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.pendingReservations) { _ = try await scanner.beginReconciliationScan() }
        #expect(try await scanner.currentUsage().projectedBytes == 7)
        #expect(try await scanner.commit(pending.id) == record)
        let fence = try await scanner.beginReconciliationScan()
        _ = try await scanner.reconcile(authoritativeRecords: [record], fence: fence)
    }

    @Test(arguments: [false, true])
    func abandonedReservationRemainsChargedUntilAuthoritativeScanCompletes(reconcileWithoutScan: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_550)
        let config = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10, reservationLifetime: 5)
        let writer = try StorageQuotaLedger(rootURL: root, configuration: config, clock: { start })
        let record = StorageQuotaRecord(scope: "files", key: "saved-before-crash", byteCount: 7, generation: 7)
        let scanned = StorageQuotaRecord(scope: record.scope, key: record.key, byteCount: record.byteCount, generation: 1)
        _ = try await writer.reserve(record)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let file = root.appending(path: "storage-quota-v1.json")
        let json = try String(contentsOf: file, encoding: .utf8)
        let owner = "\"ownerProcessID\":\(getpid())"
        try #require(json.contains(owner))
        try Data(json.replacingOccurrences(of: owner, with: "\"ownerProcessID\":\(process.processIdentifier)").utf8)
            .write(to: file, options: .atomic)
        process.terminate()
        try #require(await waitForQuotaOwnerExit(process.processIdentifier))
        let fault = QuotaOneShotFault()
        let scanner = try StorageQuotaLedger(rootURL: root, configuration: config, clock: { start.addingTimeInterval(6) },
            faultInjector: { try fault.inject($0) })
        if reconcileWithoutScan {
            let usage = try await scanner.reconcile()
            #expect(usage.reservationCount == 1)
            #expect(usage.projectedBytes == 7)
        }
        let fence = try await scanner.beginReconciliationScan()
        let duringScan = try await scanner.currentUsage()
        #expect(duringScan.reservationCount == 1)
        #expect(duringScan.projectedBytes == 7)
        let concurrent = try StorageQuotaLedger(rootURL: root, configuration: config, clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 10, projected: 11)) {
            _ = try await concurrent.reserve(.init(scope: "files", key: "another-write", byteCount: 4, generation: 1))
        }
        let other = StorageQuotaRecord(scope: "files", key: "small-write", byteCount: 2, generation: 1)
        let admitted = try await concurrent.reserve(other)
        _ = try await concurrent.commit(admitted.id)
        await #expect(throws: StorageQuotaError.staleReconciliation) {
            _ = try await scanner.reconcile(authoritativeRecords: [scanned], fence: fence)
        }
        #expect(try await scanner.currentUsage().reservationCount == 1)
        #expect(try await scanner.currentUsage().projectedBytes == 9)
        let retryFence = try await scanner.beginReconciliationScan()
        fault.arm()
        await #expect(throws: InjectedQuotaCrash.self) {
            _ = try await scanner.reconcile(authoritativeRecords: [scanned, other], fence: retryFence)
        }
        #expect(try await scanner.currentUsage().reservationCount == 1)
        #expect(try await scanner.currentUsage().projectedBytes == 9)
        _ = try await scanner.reconcile(authoritativeRecords: [scanned, other], fence: retryFence)
        let settled = try await concurrent.currentUsage()
        #expect(settled.reservationCount == 0)
        #expect(settled.committedBytes == 9)
        #expect(try await concurrent.currentRecord(scope: record.scope, key: record.key)?.generation == record.generation)
    }

    @Test func expiredReservationIsRecoveredAfterItsOwnerProcessExits() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_600)
        let configuration = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10, reservationLifetime: 5)
        let writer = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start })
        let pending = try await writer.reserve(.init(scope: "files", key: "abandoned", byteCount: 7, generation: 1))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        // Build an isolated crash fixture with the real child PID; no app or
        // account data is used, and the child is alive before the first scan.
        let file = root.appending(path: "storage-quota-v1.json")
        let json = try String(contentsOf: file, encoding: .utf8)
        let existing = "\"ownerProcessID\":\(getpid())"
        #expect(json.contains(existing))
        let replaced = json.replacingOccurrences(of: existing, with: "\"ownerProcessID\":\(process.processIdentifier)")
        try Data(replaced.utf8).write(to: file, options: .atomic)
        let scanner = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.pendingReservations) { _ = try await scanner.beginReconciliationScan() }
        #expect(try await scanner.currentUsage().reservationCount == 1)
        process.terminate()
        try #require(await waitForQuotaOwnerExit(process.processIdentifier))
        let fence = try await scanner.beginReconciliationScan()
        #expect(try await scanner.currentUsage().reservationCount == 1)
        _ = try await scanner.reconcile(authoritativeRecords: [], fence: fence)
        #expect(try await scanner.currentUsage().reservationCount == 0)
        await #expect(throws: StorageQuotaError.missingReservation(pending.id)) { _ = try await scanner.commit(pending.id) }
    }

    @Test func expiredLegacyReservationWithoutOwnerRemainsReadableAndRecoverable() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_700)
        let configuration = StorageQuotaConfiguration(perRecordBytes: 10, totalBytes: 10, reservationLifetime: 5)
        let writer = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start })
        _ = try await writer.reserve(.init(scope: "files", key: "legacy", byteCount: 7, generation: 1))
        let file = root.appending(path: "storage-quota-v1.json")
        let json = try String(contentsOf: file, encoding: .utf8)
        let field = ",\"ownerProcessID\":\(getpid())"
        #expect(json.contains(field))
        try Data(json.replacingOccurrences(of: field, with: "").utf8).write(to: file, options: .atomic)
        let scanner = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { start.addingTimeInterval(6) })
        let fence = try await scanner.beginReconciliationScan()
        #expect(try await scanner.currentUsage().reservationCount == 1)
        _ = try await scanner.reconcile(authoritativeRecords: [], fence: fence)
        #expect(try await scanner.currentUsage().reservationCount == 0)
    }

    @Test func independentlyOpenedLedgersShareTheConcurrentQuotaLimit() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let configuration = StorageQuotaConfiguration(perRecordBytes: 1, totalBytes: 5)
        let ledgers = try (0..<20).map { _ in try StorageQuotaLedger(rootURL: root, configuration: configuration) }
        let accepted = await withTaskGroup(of: StorageQuotaReservation?.self, returning: [StorageQuotaReservation].self) { group in
            for (index, ledger) in ledgers.enumerated() {
                group.addTask { try? await ledger.reserve(.init(scope: "files", key: "\(index)", byteCount: 1, generation: 1)) }
            }
            var result: [StorageQuotaReservation] = []
            for await reservation in group { if let reservation { result.append(reservation) } }
            return result
        }
        #expect(accepted.count == 5)
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        let usage = try await reopened.currentUsage()
        #expect(usage.reservationCount == 5 && usage.projectedBytes == 5)
        for reservation in accepted { _ = try await reopened.commit(reservation.id) }
        let after = try StorageQuotaLedger(rootURL: root, configuration: configuration)
        #expect(try await after.currentUsage().committedBytes == 5)
    }

    @Test(arguments: ["release", "terminate", "timeout"])
    func otherProcessCoordinatesLedgerUpdates(mode: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root)
        let marker = root.appending(path: "child-has-lock")
        let input = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", root.appending(path: ".storage-quota.lock").path, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: marker.path) else {
            Issue.record("The child process did not acquire the quota lock")
            return
        }
        let done = DispatchSemaphore(value: 0)
        let record = StorageQuotaRecord(scope: "files", key: "shared", byteCount: 7, generation: 1)
        let task = Task.detached {
            defer { done.signal() }
            return try await ledger.reserve(record)
        }
        let finished = await waitForQuotaSignal(done, seconds: mode == "timeout" ? 3 : 0.3)
        if mode == "timeout" {
            #expect(finished)
            switch await task.result {
            case .success: Issue.record("A locked ledger must not accept a reservation")
            case .failure(let error): #expect(error as? StorageQuotaError == .coordinationBusy)
            }
        } else { #expect(!finished) }
        if mode == "terminate" { process.terminate() }
        else { try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8)) }
        let reservation: StorageQuotaReservation
        if mode == "timeout" { reservation = try await ledger.reserve(record) }
        else { reservation = try await task.value }
        _ = try await ledger.commit(reservation.id)
        let reopened = try StorageQuotaLedger(rootURL: root)
        #expect(try await reopened.currentRecord(scope: record.scope, key: record.key) == record)
    }

    @Test(arguments: ["symlink", "hardlink", "directory", "fifo"])
    func unsafeQuotaLockFailsClosedAndCanRecover(mode: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root)
        let lock = root.appending(path: ".storage-quota.lock")
        let target = root.appending(path: "unrelated")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.removeItem(at: lock)
        switch mode {
        case "symlink": try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        case "hardlink": try FileManager.default.linkItem(at: target, to: lock)
        case "directory": try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        case "fifo": #expect(mkfifo(lock.path, S_IRUSR | S_IWUSR) == 0)
        default: Issue.record("Unknown lock fixture"); return
        }
        let record = StorageQuotaRecord(scope: "files", key: "safe", byteCount: 1, generation: 1)
        await #expect(throws: StorageQuotaError.unsafeRoot) { _ = try await ledger.reserve(record) }
        #expect(try Data(contentsOf: target) == Data("untouched".utf8))
        try FileManager.default.removeItem(at: lock)
        let reservation = try await ledger.reserve(record)
        _ = try await ledger.commit(reservation.id)
        #expect(try await ledger.currentRecord(scope: record.scope, key: record.key) == record)
    }

    @Test func authoritativeScanRetainsTheExistingRecordGeneration() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root)
        let current = StorageQuotaRecord(scope: "state", key: "settings", byteCount: 2, generation: 20)
        let upload = try await ledger.reserve(current)
        _ = try await ledger.commit(upload.id)
        let fence = try await ledger.beginReconciliationScan()
        let scanned = StorageQuotaRecord(scope: "state", key: "settings", byteCount: 3, generation: 1)
        _ = try await ledger.reconcile(authoritativeRecords: [scanned], fence: fence)
        let reopened = try StorageQuotaLedger(rootURL: root)
        let saved = try #require(await reopened.record(scope: "state", key: "settings"))
        #expect(saved.byteCount == 3 && saved.generation == 20)
        await #expect(throws: StorageQuotaError.staleGeneration(current: 20, proposed: 20)) {
            _ = try await reopened.reserve(.init(scope: "state", key: "settings", byteCount: 4, generation: 20))
        }
    }

    @Test func commitIsReplayableAfterCrashAndLedgerGenerationPersists() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000)
        let normal = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20), clock: { now })
        let token = UUID()
        let record = StorageQuotaRecord(scope: "messages", key: "one", byteCount: 7, generation: 1)
        _ = try await normal.reserve(record, token: token)
        let crashing = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20), clock: { now }, faultInjector: {
            if $0 == .afterCommitPersist { throw InjectedQuotaCrash.crash }
        })
        await #expect(throws: InjectedQuotaCrash.self) { _ = try await crashing.commit(token) }

        let reopened = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20), clock: { now })
        #expect(try await reopened.commit(token) == record)
        #expect(await reopened.usage().ledgerGeneration >= 2)
    }

    @Test func preRenameCrashLeavesNoPhantomReservationAndTempIsReconciled() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let token = UUID()
        let crashing = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10), faultInjector: {
            if $0 == .afterTemporaryWriteBeforeRename { throw InjectedQuotaCrash.crash }
        })
        await #expect(throws: InjectedQuotaCrash.self) {
            _ = try await crashing.reserve(.init(scope: "x", key: "y", byteCount: 5, generation: 1), token: token)
        }
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        #expect(await reopened.usage().reservationCount == 0)
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!entries.contains(where: { $0.hasPrefix(".storage-quota-") }))
    }

    @Test(arguments: ["reserve", "commit", "release", "remove", "reconcile"])
    func preRenameFailurePreservesLiveLedgerAndRetryIsDurable(operation: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = QuotaOneShotFault()
        let configuration = StorageQuotaConfiguration(perRecordBytes: 20, totalBytes: 40)
        let now = Date(timeIntervalSince1970: 1_500)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now },
            faultInjector: { try fault.inject($0) })
        let keep = StorageQuotaRecord(scope: "items", key: "keep", byteCount: 3, generation: 1)
        let first = try await ledger.reserve(keep)
        _ = try await ledger.commit(first.id)
        let pending = try await ledger.reserve(.init(scope: "items", key: "pending", byteCount: 2, generation: 1))
        if operation == "reconcile" { try await ledger.release(pending.id) }
        let scanFence = operation == "reconcile" ? try await ledger.beginReconciliationScan() : nil
        let candidate = StorageQuotaRecord(scope: "items", key: "new", byteCount: 4, generation: 1)
        let token = UUID()
        let before = await ledger.usage()
        fault.arm()
        do {
            switch operation {
            case "reserve": _ = try await ledger.reserve(candidate, token: token)
            case "commit": _ = try await ledger.commit(pending.id)
            case "release": try await ledger.release(pending.id)
            case "remove": try await ledger.remove(scope: keep.scope, key: keep.key)
            case "reconcile": _ = try await ledger.reconcile(authoritativeRecords: [candidate], fence: scanFence, now: now)
            default: Issue.record("Unknown operation"); return
            }
            Issue.record("The pre-rename failure was not injected")
        } catch { #expect(error is InjectedQuotaCrash) }

        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!files.contains { $0.hasPrefix(".storage-quota-") && $0.hasSuffix(".tmp") })
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await ledger.usage() == before)
        #expect(await ledger.usage() == reopened.usage())
        #expect(await ledger.record(scope: keep.scope, key: keep.key) == keep)
        #expect(await ledger.record(scope: candidate.scope, key: candidate.key) == nil)

        switch operation {
        case "reserve": _ = try await ledger.reserve(candidate, token: token)
        case "commit": _ = try await ledger.commit(pending.id)
        case "release": try await ledger.release(pending.id)
        case "remove": try await ledger.remove(scope: keep.scope, key: keep.key)
        case "reconcile": _ = try await ledger.reconcile(authoritativeRecords: [candidate], fence: scanFence, now: now)
        default: return
        }
        let afterRetry = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await ledger.usage() == afterRetry.usage())
        #expect(await ledger.record(scope: keep.scope, key: keep.key) == afterRetry.record(scope: keep.scope, key: keep.key))
        #expect(await ledger.record(scope: candidate.scope, key: candidate.key) == afterRetry.record(scope: candidate.scope, key: candidate.key))
        if operation == "reserve" { #expect(try await afterRetry.reserve(candidate, token: token).id == token) }
    }

    @Test(arguments: ["reserve", "commit", "release", "reconcile"])
    func postRenameFailureKeepsDurableStateInTheRunningLedger(operation: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = QuotaOneShotFault()
        let configuration = StorageQuotaConfiguration(perRecordBytes: 20, totalBytes: 40)
        let now = Date(timeIntervalSince1970: 1_600)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now },
            faultInjector: { try fault.inject($0) })
        let pending = try await ledger.reserve(.init(scope: "items", key: "pending", byteCount: 2, generation: 1))
        if operation == "reconcile" { try await ledger.release(pending.id) }
        let scanFence = operation == "reconcile" ? try await ledger.beginReconciliationScan() : nil
        let candidate = StorageQuotaRecord(scope: "items", key: "new", byteCount: 4, generation: 1)
        let token = UUID()
        switch operation {
        case "reserve": fault.arm(.afterReservationPersist)
        case "commit": fault.arm(.afterCommitPersist)
        case "release": fault.arm(.afterReleasePersist)
        case "reconcile": fault.arm(.afterReconcilePersist)
        default: Issue.record("Unknown operation"); return
        }
        do {
            switch operation {
            case "reserve": _ = try await ledger.reserve(candidate, token: token)
            case "commit": _ = try await ledger.commit(pending.id)
            case "release": try await ledger.release(pending.id)
            case "reconcile": _ = try await ledger.reconcile(authoritativeRecords: [candidate], fence: scanFence, now: now)
            default: return
            }
            Issue.record("The post-rename failure was not injected")
        } catch { #expect(error is InjectedQuotaCrash) }
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await ledger.usage() == reopened.usage())
        #expect(await ledger.record(scope: candidate.scope, key: candidate.key) == reopened.record(scope: candidate.scope, key: candidate.key))
        if operation == "reserve" {
            #expect(try await ledger.reserve(candidate, token: token).id == token)
            #expect(try await reopened.reserve(candidate, token: token).id == token)
        }
        if operation == "commit" {
            #expect(try await ledger.commit(pending.id) == pending.record)
            #expect(try await reopened.commit(pending.id) == pending.record)
        }
    }

    @Test func persistedReservationAndReleaseReplayAcrossInjectedCrashes() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let token = UUID()
        let record = StorageQuotaRecord(scope: "cache", key: "item", byteCount: 5, generation: 1)
        let reserveCrash = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10), faultInjector: {
            if $0 == .afterReservationPersist { throw InjectedQuotaCrash.crash }
        })
        await #expect(throws: InjectedQuotaCrash.self) { _ = try await reserveCrash.reserve(record, token: token) }
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        #expect(try await reopened.reserve(record, token: token).id == token)

        let releaseCrash = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10), faultInjector: {
            if $0 == .afterReleasePersist { throw InjectedQuotaCrash.crash }
        })
        await #expect(throws: InjectedQuotaCrash.self) { try await releaseCrash.release(token) }
        let afterRelease = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        #expect(await afterRelease.usage().reservationCount == 0)
    }

    @Test func generationRejectsStaleWritersAndTokenPayloadChanges() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20))
        let first = try await ledger.reserve(.init(scope: "settings", key: "main", byteCount: 2, generation: 2))
        _ = try await ledger.commit(first.id)
        await #expect(throws: StorageQuotaError.staleGeneration(current: 2, proposed: 2)) {
            _ = try await ledger.reserve(.init(scope: "settings", key: "main", byteCount: 3, generation: 2))
        }
        let token = UUID()
        _ = try await ledger.reserve(.init(scope: "settings", key: "other", byteCount: 1, generation: 1), token: token)
        await #expect(throws: StorageQuotaError.reservationConflict) {
            _ = try await ledger.reserve(.init(scope: "settings", key: "changed", byteCount: 1, generation: 1), token: token)
        }
    }

    @Test func reconcileWaitsForLiveOwnerBeforeUsingAuthoritativeRecords() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_000)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20, reservationLifetime: 5), clock: { start })
        let pending = try await ledger.reserve(.init(scope: "orphan", key: "pending", byteCount: 4, generation: 1))
        let later = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20, reservationLifetime: 5), clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.pendingReservations) {
            _ = try await later.beginReconciliationScan(now: start.addingTimeInterval(6))
        }
        #expect(try await later.commit(pending.id) == pending.record)
        let authoritative = StorageQuotaRecord(scope: "actual", key: "row", byteCount: 6, contentID: "same", generation: 4)
        let fence = try await ledger.beginReconciliationScan(now: start.addingTimeInterval(6))
        let usage = try await ledger.reconcile(authoritativeRecords: [authoritative], fence: fence, now: start.addingTimeInterval(6))
        #expect(usage.committedBytes == 6)
        #expect(usage.reservationCount == 0)
        #expect(await ledger.record(scope: "orphan", key: "pending") == nil)
        #expect(await ledger.record(scope: "actual", key: "row") == authoritative)
    }

    @Test func quotaDirectoryAndLedgerArePrivateAndSymlinkRootIsRejected() async throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "quota")
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        let reservation = try await ledger.reserve(.init(scope: "a", key: "b", byteCount: 1, generation: 1))
        _ = try await ledger.commit(reservation.id)
        #expect(mode(root) == 0o700)
        #expect(mode(root.appending(path: "storage-quota-v1.json")) == 0o600)

        let link = sandbox.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: StorageQuotaError.unsafeRoot) { _ = try StorageQuotaLedger(rootURL: link) }
    }

    @Test(arguments: ["dangling", "symlink", "hardlink", "directory", "fifo"])
    func unsafeLedgerFileIsNeverTreatedAsAnEmptyLedger(mode: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let original = try StorageQuotaLedger(rootURL: root)
        let pending = try await original.reserve(.init(scope: "files", key: "existing", byteCount: 5, generation: 1))
        _ = try await original.commit(pending.id)
        let ledgerFile = root.appending(path: "storage-quota-v1.json")
        let originalBytes = try Data(contentsOf: ledgerFile)
        let target = root.appending(path: "other")
        try originalBytes.write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
        try FileManager.default.removeItem(at: ledgerFile)
        switch mode {
        case "dangling": try FileManager.default.createSymbolicLink(at: ledgerFile, withDestinationURL: root.appending(path: "missing"))
        case "symlink": try FileManager.default.createSymbolicLink(at: ledgerFile, withDestinationURL: target)
        case "hardlink": try FileManager.default.linkItem(at: target, to: ledgerFile)
        case "directory": try FileManager.default.createDirectory(at: ledgerFile, withIntermediateDirectories: false)
        case "fifo": #expect(mkfifo(ledgerFile.path, S_IRUSR | S_IWUSR) == 0)
        default: Issue.record("Unknown ledger fixture"); return
        }
        #expect(throws: StorageQuotaError.corruptLedger) { _ = try StorageQuotaLedger(rootURL: root) }
        await #expect(throws: StorageQuotaError.corruptLedger) {
            _ = try await original.reserve(.init(scope: "files", key: "new", byteCount: 1, generation: 1))
        }
        #expect(try Data(contentsOf: target) == originalBytes)
        #expect(self.mode(target) == 0o640)
    }

    @Test func emptyCASIdentityCannotCollapseUnrelatedRecords() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        await #expect(throws: StorageQuotaError.invalidRecord) {
            _ = try await ledger.reserve(.init(scope: "a", key: "b", byteCount: 1, contentID: "", generation: 1))
        }
    }

    private func makeSandbox() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }
    private func mode(_ url: URL) -> mode_t {
        var info = stat(); guard lstat(url.path, &info) == 0 else { return 0 }; return info.st_mode & 0o777
    }
}
