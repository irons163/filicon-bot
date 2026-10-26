import Darwin
import Foundation
import Testing
import FiliconAppServices

private enum InjectedQuotaCrash: Error { case crash }

private final class QuotaRenameHold: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var armed = false
    private var entered = false
    private var released = false
    func arm() { lock.withLock { armed = true } }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; signal.signal() } } }
    func inject(_ point: StorageQuotaFaultPoint) {
        lock.lock()
        guard armed, point == .afterTemporaryWriteBeforeRename else { lock.unlock(); return }
        armed = false; entered = true; lock.unlock()
        #expect(signal.wait(timeout: .now() + 10) == .success)
    }
}

private final class OneShotQuotaRemovalFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: StorageQuotaFaultPoint?
    private var hits = 0
    var count: Int { lock.withLock { hits } }
    func arm(_ point: StorageQuotaFaultPoint = .afterTemporaryWriteBeforeRename) { lock.withLock { armed = point } }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let fire = lock.withLock {
            guard armed == point else { return false }
            armed = nil; hits += 1
            return true
        }
        if fire { throw InjectedQuotaCrash.crash }
    }
}

@Suite("App-wide storage quota")
struct StorageQuotaTests {
    @Test(arguments: ["commit", "release"], [false, true])
    func pendingReservationsKeepTheirCounterCompletionRoom(firstAction: String, reversed: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000), setup = try StorageQuotaLedger(rootURL: root, clock: { Date(timeIntervalSince1970: 1_000) })
        let peer = StorageQuotaRecord(scope: "records", key: "peer", byteCount: 3, generation: 1)
        let first = StorageQuotaRecord(scope: "records", key: "first", byteCount: 5, generation: 1)
        let second = StorageQuotaRecord(scope: "records", key: "second", byteCount: 7, generation: 1)
        let peerToken = try await setup.reserve(peer).id; _ = try await setup.commit(peerToken)
        let firstToken = try await setup.reserve(first).id
        let file = root.appending(path: "storage-quota-v1.json"), original = try String(contentsOf: file, encoding: .utf8)
        let expression = try NSRegularExpression(pattern: #""ledgerGeneration"\s*:\s*[0-9]+"#)
        let range = NSRange(original.startIndex..., in: original)
        try #require(expression.numberOfMatches(in: original, range: range) == 1)
        let fixture = expression.stringByReplacingMatches(in: original, range: range, withTemplate: "\"ledgerGeneration\":\(UInt64.max - 3)")
        try fixture.write(to: file, atomically: true, encoding: .utf8)
        let ledger = try StorageQuotaLedger(rootURL: root, clock: { now }), secondToken = try await ledger.reserve(second).id
        let before = await ledger.usage(), bytes = try Data(contentsOf: file)
        #expect(before.ledgerGeneration == .max - 2 && before.reservationCount == 2)
        await #expect(throws: StorageQuotaError.generationExhausted) {
            _ = try await ledger.reserve(.init(scope: "records", key: "third", byteCount: 1, generation: 1))
        }
        await #expect(throws: StorageQuotaError.generationExhausted) { try await ledger.remove(scope: peer.scope, key: peer.key) }
        await #expect(throws: StorageQuotaError.generationExhausted) { _ = try await ledger.reconcile(authoritativeRecords: [peer], now: now) }
        #expect(await ledger.usage() == before)
        #expect(try Data(contentsOf: file) == bytes)
        let completedFirst = reversed ? secondToken : firstToken, completedRecord = reversed ? second : first
        let completedLast = reversed ? firstToken : secondToken, lastRecord = reversed ? first : second
        if firstAction == "commit" { #expect(try await ledger.commit(completedFirst) == completedRecord) }
        else { try await ledger.release(completedFirst) }
        #expect(await ledger.usage().ledgerGeneration == .max - 1)
        #expect(try await ledger.commit(completedLast) == lastRecord)
        let disk = try StorageQuotaLedger(rootURL: root, clock: { now })
        #expect(await ledger.usage() == (await disk.usage()))
        let finalUsage = await disk.usage()
        #expect(finalUsage.ledgerGeneration == .max && finalUsage.reservationCount == 0)
        #expect(await disk.record(scope: peer.scope, key: peer.key) == peer)
        #expect(await disk.record(scope: completedRecord.scope, key: completedRecord.key) == (firstAction == "commit" ? completedRecord : nil))
    }

    @Test(arguments: ["reserve", "commit", "release", "remove", "reconcile"], [false, true])
    func ledgerCounterLimitKeepsFailedMutationsOffDiskAndOutOfMemory(operation: String, exhausted: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000), setup = try StorageQuotaLedger(rootURL: root, clock: { Date(timeIntervalSince1970: 1_000) })
        let peer = StorageQuotaRecord(scope: "records", key: "peer", byteCount: 3, generation: 5)
        let target = StorageQuotaRecord(scope: "records", key: "target", byteCount: 5, generation: 3)
        let pending = StorageQuotaRecord(scope: "records", key: "pending", byteCount: 11, generation: 1)
        let fresh = StorageQuotaRecord(scope: "records", key: "new", byteCount: 13, generation: 1)
        let updated = StorageQuotaRecord(scope: "records", key: "target", byteCount: 17, generation: 4)
        let peerToken = try await setup.reserve(peer).id; _ = try await setup.commit(peerToken)
        let targetToken = try await setup.reserve(target).id; _ = try await setup.commit(targetToken)
        let pendingToken = try await setup.reserve(pending).id, freshToken = UUID()
        let file = root.appending(path: "storage-quota-v1.json")
        let original = try String(contentsOf: file, encoding: .utf8)
        let expression = try NSRegularExpression(pattern: #""ledgerGeneration"\s*:\s*[0-9]+"#)
        let range = NSRange(original.startIndex..., in: original)
        try #require(expression.numberOfMatches(in: original, range: range) == 1)
        let pendingAfterWrite = operation == "reserve" ? 2 : ["commit", "release"].contains(operation) ? 0 : 1
        let limit = exhausted ? UInt64.max : UInt64.max - UInt64(pendingAfterWrite + 1)
        let fixture = expression.stringByReplacingMatches(in: original, range: range, withTemplate: "\"ledgerGeneration\":\(limit)")
        try fixture.write(to: file, atomically: true, encoding: .utf8)
        let ledger = try StorageQuotaLedger(rootURL: root, clock: { now })
        let before = await ledger.usage(), beforeBytes = try Data(contentsOf: file)
        #expect(before.ledgerGeneration == limit)
        do {
            if operation == "reserve" { _ = try await ledger.reserve(fresh, token: freshToken) }
            else if operation == "commit" { _ = try await ledger.commit(pendingToken) }
            else if operation == "release" { try await ledger.release(pendingToken) }
            else if operation == "remove" { try await ledger.remove(scope: target.scope, key: target.key) }
            else { _ = try await ledger.reconcile(authoritativeRecords: [peer, updated]) }
            #expect(!exhausted)
        } catch {
            #expect(exhausted)
            #expect(error as? StorageQuotaError == .corruptLedger)
        }
        let disk = try StorageQuotaLedger(rootURL: root, clock: { now }), live = await ledger.usage(), durable = await disk.usage()
        #expect(live == durable && durable.ledgerGeneration == (exhausted ? .max : limit + 1))
        #expect(await ledger.record(scope: peer.scope, key: peer.key) == peer)
        if exhausted { #expect(live == before); #expect(try Data(contentsOf: file) == beforeBytes) }
        else {
            #expect(durable.recordCount == (operation == "commit" ? 3 : operation == "remove" ? 1 : 2))
            #expect(durable.reservationCount == (operation == "reserve" ? 2 : ["commit", "release"].contains(operation) ? 0 : 1))
            #expect(await ledger.record(scope: target.scope, key: target.key) == (operation == "remove" ? nil : operation == "reconcile" ? updated : target))
            if operation == "reserve" { #expect(try await ledger.reserve(fresh, token: freshToken).id == freshToken) }
            else if operation == "commit" { #expect(try await ledger.commit(pendingToken) == pending) }
            else if operation == "release" { try await ledger.release(pendingToken) }
            else if operation == "remove" { try await ledger.remove(scope: target.scope, key: target.key) }
        }
        let snapshot = await ledger.usage(), bytes = try Data(contentsOf: file)
        let keys = ["peer", "target", "pending", "new", "blocked"]
        var records: [StorageQuotaRecord?] = []
        for key in keys { records.append(await ledger.record(scope: "records", key: key)) }
        let unavailable: StorageQuotaError = snapshot.ledgerGeneration == .max ? .corruptLedger : .generationExhausted
        await #expect(throws: unavailable) {
            _ = try await ledger.reserve(.init(scope: "records", key: "blocked", byteCount: 1, generation: 1))
        }
        #expect(await ledger.usage() == snapshot)
        #expect(try Data(contentsOf: file) == bytes)
        for (index, key) in keys.enumerated() { #expect(await ledger.record(scope: "records", key: key) == records[index]) }
        #expect(try await ledger.commit(peerToken) == peer)
        #expect(try await ledger.commit(targetToken) == target)
        try await ledger.release(UUID())
        try await ledger.remove(scope: "missing", key: "record")
        #expect(await ledger.usage() == snapshot)
        #expect(try Data(contentsOf: file) == bytes)
        let reopened = try StorageQuotaLedger(rootURL: root, clock: { now })
        #expect(await reopened.usage() == snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".storage-quota-") })
    }

    @Test(arguments: ["reserve", "commit", "release"], [false, true])
    func sameLedgerRetryAfterPersistenceFailureMatchesDurableState(operation: String, persisted: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = OneShotQuotaRemovalFault(), now = Date(timeIntervalSince1970: 1_000)
        let ledger = try StorageQuotaLedger(rootURL: root, clock: { now }, faultInjector: { try fault.inject($0) })
        let peer = StorageQuotaRecord(scope: "records", key: "peer", byteCount: 3, generation: 5)
        let peerToken = UUID(), token = UUID()
        _ = try await ledger.reserve(peer, token: peerToken); _ = try await ledger.commit(peerToken)
        let target = StorageQuotaRecord(scope: "records", key: "target", byteCount: 5, generation: 2)
        if operation != "reserve" { _ = try await ledger.reserve(target, token: token) }
        let before = await ledger.usage(), file = root.appending(path: "storage-quota-v1.json")
        let originalBytes = try Data(contentsOf: file)
        let point: StorageQuotaFaultPoint = !persisted ? .afterTemporaryWriteBeforeRename
            : operation == "reserve" ? .afterReservationPersist : operation == "commit" ? .afterCommitPersist : .afterReleasePersist
        fault.arm(point)
        await #expect(throws: InjectedQuotaCrash.self) {
            if operation == "reserve" { _ = try await ledger.reserve(target, token: token) }
            else if operation == "commit" { _ = try await ledger.commit(token) }
            else { try await ledger.release(token) }
        }
        #expect(fault.count == 1)
        let disk = try StorageQuotaLedger(rootURL: root, clock: { now })
        let live = await ledger.usage(), durable = await disk.usage()
        #expect(live == durable)
        #expect(try await ledger.commit(peerToken) == peer)
        #expect(await ledger.record(scope: peer.scope, key: peer.key) == peer)
        #expect(live.ledgerGeneration == before.ledgerGeneration + (persisted ? 1 : 0))
        if !persisted {
            #expect(live == before)
            #expect(try Data(contentsOf: file) == originalBytes)
        }
        if operation == "reserve" { #expect(try await ledger.reserve(target, token: token).id == token) }
        else if operation == "commit" { #expect(try await ledger.commit(token) == target) }
        else { try await ledger.release(token) }
        let afterRetry = await ledger.usage()
        let retryDisk = try StorageQuotaLedger(rootURL: root, clock: { now })
        #expect(afterRetry == (await retryDisk.usage()))
        #expect(afterRetry.ledgerGeneration == before.ledgerGeneration + 1)
        #expect(afterRetry.reservationCount == (operation == "reserve" ? 1 : 0))
        #expect(afterRetry.committedBytes == (operation == "commit" ? 8 : 3))
        #expect(await retryDisk.record(scope: target.scope, key: target.key) == (operation == "commit" ? target : nil))
        if operation == "reserve" { _ = try await ledger.reserve(target, token: token) }
        else if operation == "commit" { _ = try await ledger.commit(token) }
        else { try await ledger.release(token) }
        #expect(await ledger.usage() == afterRetry)
    }

    @Test(arguments: [1, 8])
    func openingLiveReadersCannotDeleteAnActiveCommitTemporary(readers: Int) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000), hold = QuotaRenameHold()
        defer { hold.release() }
        let ledger = try StorageQuotaLedger(rootURL: root, clock: { now }, faultInjector: { hold.inject($0) })
        let record = StorageQuotaRecord(scope: "conversation", key: "native-input", byteCount: 7, generation: 1)
        let reservation = try await ledger.reserve(record)
        hold.arm()
        let commit = Task { try await ledger.commit(reservation.id) }
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        let temporary = try #require(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(".storage-quota-") && $0.pathExtension == "tmp" })
        for _ in 0..<readers {
            let reader = try StorageQuotaLedger(rootURL: root, clock: { now })
            let snapshot = await reader.usage()
            #expect(snapshot.reservationCount == 1)
            #expect(snapshot.committedBytes == 0)
            #expect(snapshot.ledgerGeneration == 1)
        }
        #expect(FileManager.default.fileExists(atPath: temporary.path))
        hold.release()
        switch await commit.result {
        case .success(let stored): #expect(stored == record)
        case .failure(let error): Issue.record("A live reader interrupted quota commit: \(error)")
        }
        let reopened = try StorageQuotaLedger(rootURL: root, clock: { now })
        let durable = await reopened.usage(), memory = await ledger.usage()
        #expect(durable.reservationCount == 0)
        #expect(durable.committedBytes == 7)
        #expect(durable == memory)
        #expect(try await reopened.commit(reservation.id) == record)
    }

    @Test func abandonedTemporariesAreCleanedOnlyAfterTheirFileLockIsReleased() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        _ = try StorageQuotaLedger(rootURL: root)
        let temporary = root.appending(path: ".storage-quota-abandoned.tmp")
        do {
            let holder = open(root.appending(path: "storage-quota-v1.lock").path, O_RDWR | O_CLOEXEC)
            #expect(holder >= 0)
            defer { if holder >= 0 { close(holder) } }
            #expect(flock(holder, LOCK_EX | LOCK_NB) == 0)
            try Data("Interrupted write".utf8).write(to: temporary)
            let reader = try StorageQuotaLedger(rootURL: root)
            #expect(await reader.usage().reservationCount == 0)
            #expect(FileManager.default.fileExists(atPath: temporary.path))
        }
        let reopened = try StorageQuotaLedger(rootURL: root)
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
        let reservation = try await reopened.reserve(.init(scope: "after-lock", key: "record", byteCount: 1, generation: 1))
        _ = try await reopened.commit(reservation.id)
        #expect(await reopened.usage().reservationCount == 0)
    }

    @Test(arguments: ["symlink", "hardlink", "directory"])
    func rejectsUnsafeTemporaryFileLocksWithoutChangingTheirTargets(kind: String) throws {
        let sandbox = try makeSandbox(); defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "quota"), target = sandbox.appending(path: "outside.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data("Outside lock target".utf8)
        try bytes.write(to: target)
        #expect(chmod(target.path, 0o644) == 0)
        let lock = root.appending(path: "storage-quota-v1.lock")
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target) }
        else if kind == "hardlink" { try FileManager.default.linkItem(at: target, to: lock) }
        else { try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true) }
        #expect(throws: StorageQuotaError.unsafeRoot) { _ = try StorageQuotaLedger(rootURL: root) }
        #expect(try Data(contentsOf: target) == bytes)
        #expect(mode(target) == 0o644)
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

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReconcilePersist])
    func reconciliationPersistenceFailureKeepsMemoryAndDiskConsistent(point: StorageQuotaFaultPoint) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = OneShotQuotaRemovalFault(), now = Date(timeIntervalSince1970: 1_000)
        let configuration = StorageQuotaConfiguration(perRecordBytes: 16, totalBytes: 16)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now }, faultInjector: { try fault.inject($0) })
        let original = StorageQuotaRecord(scope: "records", key: "target", byteCount: 4, generation: 3)
        let peer = StorageQuotaRecord(scope: "records", key: "peer", byteCount: 3, generation: 8)
        let first = try await ledger.reserve(original); _ = try await ledger.commit(first.id)
        let second = try await ledger.reserve(peer); _ = try await ledger.commit(second.id)
        _ = try await ledger.reserve(.init(scope: "records", key: "target", byteCount: 5, generation: 4))
        let before = await ledger.usage(), ledgerURL = root.appending(path: "storage-quota-v1.json")
        let beforeBytes = try Data(contentsOf: ledgerURL)
        let replacement = StorageQuotaRecord(scope: "records", key: "target", byteCount: 6, generation: 5)
        fault.arm(point)
        await #expect(throws: InjectedQuotaCrash.self) {
            _ = try await ledger.reconcile(authoritativeRecords: [replacement, peer])
        }
        #expect(fault.count == 1)
        let disk = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        let liveUsage = await ledger.usage(), diskUsage = await disk.usage()
        let liveRecord = await ledger.record(scope: "records", key: "target"), diskRecord = await disk.record(scope: "records", key: "target")
        let diskPeer = await disk.record(scope: "records", key: "peer")
        let persisted = point == .afterReconcilePersist
        #expect(liveUsage == diskUsage)
        #expect(liveRecord == diskRecord && liveRecord == (persisted ? replacement : original))
        #expect(diskPeer == peer)
        #expect(liveUsage.committedBytes == (persisted ? 9 : 7))
        #expect(liveUsage.projectedBytes == (persisted ? 9 : 8))
        #expect(liveUsage.reservationCount == (persisted ? 0 : 1))
        #expect(liveUsage.ledgerGeneration == before.ledgerGeneration + (persisted ? 1 : 0))
        #expect((try Data(contentsOf: ledgerURL) == beforeBytes) == !persisted)
        let settled = try await ledger.reconcile(authoritativeRecords: [replacement, peer])
        #expect(settled.committedBytes == 9 && settled.projectedBytes == 9 && settled.reservationCount == 0)
        let replay = try await ledger.commit(first.id)
        #expect(replay == original)
        #expect(await ledger.usage() == settled)
        let final = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await final.usage() == settled)
        #expect(await final.record(scope: "records", key: "target") == replacement)
    }

    @Test func reconcileUsesAuthoritativeRecordsAndExpiresReservations() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 2_000)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20, reservationLifetime: 5), clock: { start })
        let pending = try await ledger.reserve(.init(scope: "orphan", key: "pending", byteCount: 4, generation: 1))
        let later = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 20, reservationLifetime: 5), clock: { start.addingTimeInterval(6) })
        await #expect(throws: StorageQuotaError.expiredReservation(pending.id)) { _ = try await later.commit(pending.id) }
        let authoritative = StorageQuotaRecord(scope: "actual", key: "row", byteCount: 6, contentID: "same", generation: 4)
        let usage = try await ledger.reconcile(authoritativeRecords: [authoritative], now: start.addingTimeInterval(6))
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
        #expect(mode(root.appending(path: "storage-quota-v1.lock")) == 0o600)

        let link = sandbox.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        #expect(throws: StorageQuotaError.unsafeRoot) { _ = try StorageQuotaLedger(rootURL: link) }
    }

    @Test func emptyCASIdentityCannotCollapseUnrelatedRecords() async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 10, totalBytes: 10))
        await #expect(throws: StorageQuotaError.invalidRecord) {
            _ = try await ledger.reserve(.init(scope: "a", key: "b", byteCount: 1, contentID: "", generation: 1))
        }
    }

    @Test(arguments: [false, true], ["none", "matching", "stale"])
    func failedRemovalKeepsDurableChargeAndCanRetry(sharedContent: Bool, guardMode: String) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000), fault = OneShotQuotaRemovalFault()
        let configuration = StorageQuotaConfiguration(perRecordBytes: 20, totalBytes: 20)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now },
            faultInjector: { try fault.inject($0) })
        let target = StorageQuotaRecord(scope: "conversation", key: "target", byteCount: 8,
            contentID: sharedContent ? "shared-content" : nil, generation: 3)
        let peer = StorageQuotaRecord(scope: "conversation", key: "peer", byteCount: sharedContent ? 8 : 2,
            contentID: sharedContent ? "shared-content" : nil, generation: 7)
        let targetToken = UUID(), peerToken = UUID(), pendingToken = UUID()
        _ = try await ledger.reserve(target, token: targetToken); _ = try await ledger.commit(targetToken)
        _ = try await ledger.reserve(peer, token: peerToken); _ = try await ledger.commit(peerToken)
        let pendingRecord = StorageQuotaRecord(scope: "pending", key: "untouched", byteCount: 4, generation: 1)
        let pending = try await ledger.reserve(pendingRecord, token: pendingToken)
        let before = await ledger.usage()
        let ledgerURL = root.appending(path: "storage-quota-v1.json")
        let durableBefore = try Data(contentsOf: ledgerURL)
        fault.arm()
        if guardMode == "stale" {
            await #expect(throws: StorageQuotaError.staleGeneration(current: 3, proposed: 2)) {
                try await ledger.remove(scope: target.scope, key: target.key, expectedGeneration: 2)
            }
            #expect(fault.count == 0)
            #expect(await ledger.usage() == before)
            #expect(try Data(contentsOf: ledgerURL) == durableBefore)
            return
        }
        let expectedGeneration: UInt64? = guardMode == "matching" ? 3 : nil
        await #expect(throws: InjectedQuotaCrash.self) {
            try await ledger.remove(scope: target.scope, key: target.key, expectedGeneration: expectedGeneration)
        }
        #expect(fault.count == 1)
        #expect(await ledger.usage() == before)
        #expect(await ledger.record(scope: target.scope, key: target.key) == target)
        #expect(await ledger.record(scope: peer.scope, key: peer.key) == peer)
        #expect(try await ledger.reserve(pendingRecord, token: pendingToken) == pending)
        #expect(try Data(contentsOf: ledgerURL) == durableBefore)
        let reopenedBefore = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await reopenedBefore.usage() == before)

        try await ledger.remove(scope: target.scope, key: target.key, expectedGeneration: expectedGeneration)
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        let after = await reopened.usage()
        #expect(await ledger.record(scope: target.scope, key: target.key) == nil)
        #expect(await reopened.record(scope: target.scope, key: target.key) == nil)
        #expect(await reopened.record(scope: peer.scope, key: peer.key) == peer)
        #expect(await ledger.usage() == after)
        #expect(after.recordCount == 1 && after.reservationCount == 1)
        #expect(after.committedBytes == (sharedContent ? 8 : 2))
        #expect(after.projectedBytes == (sharedContent ? 12 : 6))
        #expect(after.ledgerGeneration == before.ledgerGeneration + 1)
        #expect(try await reopened.reserve(pendingRecord, token: pendingToken) == pending)
        #expect(try await reopened.commit(targetToken) == target)
        #expect(try await reopened.commit(peerToken) == peer)
        #expect(await reopened.record(scope: target.scope, key: target.key) == nil)
        try await ledger.remove(scope: peer.scope, key: peer.key, expectedGeneration: peer.generation)
        let last = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        let final = await last.usage()
        #expect(final.committedBytes == 0 && final.projectedBytes == 4)
        #expect(final.recordCount == 0 && final.reservationCount == 1)
        #expect(final.ledgerGeneration == before.ledgerGeneration + 2)
        #expect(try await last.reserve(pendingRecord, token: pendingToken) == pending)
    }

    @Test(arguments: [false, true])
    func failedRemovalCannotFundAnotherReservation(heldReservation: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let fault = OneShotQuotaRemovalFault()
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: .init(perRecordBytes: 20, totalBytes: 20),
            faultInjector: { try fault.inject($0) })
        let target = try await ledger.reserve(.init(scope: "records", key: "target", byteCount: 14, generation: 1))
        _ = try await ledger.commit(target.id)
        let peer = try await ledger.reserve(.init(scope: "records", key: "peer", byteCount: 2, generation: 1))
        _ = try await ledger.commit(peer.id)
        if heldReservation { _ = try await ledger.reserve(.init(scope: "pending", key: "untouched", byteCount: 2, generation: 1)) }
        let before = await ledger.usage()
        fault.arm()
        await #expect(throws: InjectedQuotaCrash.self) { try await ledger.remove(scope: "records", key: "target") }
        await #expect(throws: StorageQuotaError.totalExceeded(limit: 20, projected: 21)) {
            _ = try await ledger.reserve(.init(scope: "records", key: "new", byteCount: heldReservation ? 3 : 5, generation: 1))
        }
        #expect(await ledger.usage() == before)
    }

    @Test(arguments: [false, true])
    func durableRemovalErrorKeepsCommittedStateAndRetryIsIdempotent(sharedContent: Bool) async throws {
        let root = try makeSandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let now = Date(timeIntervalSince1970: 1_000), fault = OneShotQuotaRemovalFault()
        let configuration = StorageQuotaConfiguration(perRecordBytes: 20, totalBytes: 20)
        let ledger = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now },
            faultInjector: { try fault.inject($0) })
        let target = StorageQuotaRecord(scope: "conversation", key: "target", byteCount: 8,
            contentID: sharedContent ? "shared-content" : nil, generation: 3)
        let peer = StorageQuotaRecord(scope: "conversation", key: "peer", byteCount: sharedContent ? 8 : 2,
            contentID: sharedContent ? "shared-content" : nil, generation: 7)
        let targetToken = UUID(), peerToken = UUID(), pendingToken = UUID()
        _ = try await ledger.reserve(target, token: targetToken); _ = try await ledger.commit(targetToken)
        _ = try await ledger.reserve(peer, token: peerToken); _ = try await ledger.commit(peerToken)
        let pendingRecord = StorageQuotaRecord(scope: "pending", key: "untouched", byteCount: 4, generation: 1)
        let pending = try await ledger.reserve(pendingRecord, token: pendingToken)
        let before = await ledger.usage(), ledgerURL = root.appending(path: "storage-quota-v1.json")
        let durableBefore = try Data(contentsOf: ledgerURL)
        fault.arm(.afterRemovePersist)
        await #expect(throws: InjectedQuotaCrash.self) {
            try await ledger.remove(scope: target.scope, key: target.key, expectedGeneration: target.generation)
        }
        #expect(fault.count == 1)
        let reopened = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        let after = await reopened.usage(), durableAfter = try Data(contentsOf: ledgerURL)
        #expect(durableAfter != durableBefore)
        #expect(await ledger.record(scope: target.scope, key: target.key) == nil)
        #expect(await reopened.record(scope: target.scope, key: target.key) == nil)
        #expect(await reopened.record(scope: peer.scope, key: peer.key) == peer)
        #expect(await ledger.usage() == after)
        #expect(after.recordCount == 1 && after.reservationCount == 1)
        #expect(after.committedBytes == (sharedContent ? 8 : 2))
        #expect(after.projectedBytes == (sharedContent ? 12 : 6))
        #expect(after.ledgerGeneration == before.ledgerGeneration + 1)
        #expect(try await ledger.reserve(pendingRecord, token: pendingToken) == pending)
        #expect(try await reopened.commit(targetToken) == target)
        #expect(try await reopened.commit(peerToken) == peer)
        #expect(await reopened.record(scope: target.scope, key: target.key) == nil)

        // Repeating an already durable removal must neither persist again nor
        // invoke its post-persist fault, even with an expected generation.
        fault.arm(.afterRemovePersist)
        try await ledger.remove(scope: target.scope, key: target.key, expectedGeneration: target.generation)
        #expect(fault.count == 1)
        #expect(await ledger.usage() == after)
        #expect(try Data(contentsOf: ledgerURL) == durableAfter)
        let final = try StorageQuotaLedger(rootURL: root, configuration: configuration, clock: { now })
        #expect(await final.usage() == after)
        #expect(try await final.reserve(pendingRecord, token: pendingToken) == pending)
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
