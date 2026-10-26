import CryptoKit
import Foundation
import Testing
import XCTest
import CustomDump
import FiliconAppServices
import FiliconAgents
import FiliconDomain
import FiliconPersistence
@testable import Filicon

private actor QuotaWriteGate {
    var entered = false
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private actor QuotaWriteProbe {
    var started = false
    var finished = false
    var operations: [String] = []
    func start() { started = true }
    func finish() { finished = true }
    func record(_ value: String) { operations.append(value) }
}

private actor QueuedQuotaWriteProbe {
    var started: Set<Int> = []
    var operations: [Int] = []
    func start(_ index: Int) { started.insert(index) }
    func execute(_ index: Int) { operations.append(index) }
}

private enum InjectedQuotaWriteFailure: Error, Equatable { case operation, persisted }

private struct QuotaGenerationRequest: Codable {
    let root: URL
    let output: URL
    let generation: UInt64
    let action: String
}

private struct QuotaGenerationResponse: Codable {
    let pid: Int32
    let generation: UInt64?
    let nativeRan: Bool
    let error: String?
    let unchangedOnFailure: Bool
    let reservations: Int
    let peerPreserved: Bool
    let sameWriterContinues: Bool
}

final class QuotaGenerationProcessWorker: XCTestCase {
    override class var defaultTestSuite: XCTestSuite {
        guard ProcessInfo.processInfo.environment["FILICON_QUOTA_GENERATION_REQUEST"] != nil else {
            return XCTestSuite(name: "Quota generation child worker (inactive)")
        }
        return super.defaultTestSuite
    }

    func testRunGeneration() async throws {
        let input = try XCTUnwrap(ProcessInfo.processInfo.environment["FILICON_QUOTA_GENERATION_REQUEST"])
        let request = try JSONDecoder().decode(QuotaGenerationRequest.self, from: Data(contentsOf: URL(fileURLWithPath: input)))
        let ledger = try StorageQuotaLedger.live(dataRoot: request.root), writer = AppQuotaWriter(ledger: ledger)
        let peer = StorageQuotaRecord(scope: "settings", key: "peer", byteCount: 17, generation: 1)
        let target = StorageQuotaRecord(scope: "conversation", key: "target", byteCount: 3, generation: request.generation)
        _ = try await ledger.reconcile(authoritativeRecords: request.generation == 0 ? [peer] : [peer, target])
        let file = request.root.appending(path: "quota/storage-quota-v1.json"), marker = request.root.appending(path: "native-ran")
        let before = try Data(contentsOf: file), beforeUsage = await ledger.usage()
        var operationError: String?
        do {
            if request.action == "retire" {
                try await writer.retire(scope: "conversation", key: "target") { try Data().write(to: marker) }
            } else {
                try await writer.perform(scope: "conversation", key: "target", data: Data([4, 5, 6, 7])) { try Data().write(to: marker) }
            }
        } catch {
            operationError = (error as? StorageQuotaError) == .generationExhausted ? "generationExhausted" : String(describing: error)
        }
        let disk = try StorageQuotaLedger.live(dataRoot: request.root), current = await disk.record(scope: "conversation", key: "target")
        let usage = await disk.usage(), savedPeer = await disk.record(scope: "settings", key: "peer")
        let unchanged = try Data(contentsOf: file) == before && usage == beforeUsage
        try await writer.retire(scope: "conversation", key: "target") { }
        try await writer.perform(scope: "settings", key: "independent", data: Data([8])) { }
        let continued = await ledger.record(scope: "settings", key: "independent")
        let response = QuotaGenerationResponse(pid: ProcessInfo.processInfo.processIdentifier, generation: current?.generation,
            nativeRan: FileManager.default.fileExists(atPath: marker.path), error: operationError, unchangedOnFailure: unchanged,
            reservations: usage.reservationCount, peerPreserved: savedPeer == peer, sameWriterContinues: continued?.generation == 1)
        try JSONEncoder().encode(response).write(to: request.output.appending(path: "response.json"), options: .atomic)
    }
}

private final class QuotaGenerationExit: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var finished: Bool { lock.withLock { value } }
    func finish() { lock.withLock { value = true } }
}

private final class QuotaWriterRenameHold: @unchecked Sendable {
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

private final class SingleQuotaWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed: StorageQuotaFaultPoint?
    private var fired = 0
    private var observed: StorageQuotaFaultPoint?
    var count: Int { lock.withLock { fired } }
    var point: StorageQuotaFaultPoint? { lock.withLock { observed } }
    func arm(_ point: StorageQuotaFaultPoint) { lock.withLock { armed = point } }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let fire = lock.withLock {
            guard armed == point else { return false }
            armed = nil; fired += 1; observed = point
            return true
        }
        if fire { throw InjectedQuotaWriteFailure.persisted }
    }
}

private final class QuotaReleaseFault: @unchecked Sendable {
    private let lock = NSLock()
    private var point: StorageQuotaFaultPoint = .afterTemporaryWriteBeforeRename
    private var remaining = 0, fired = 0
    var count: Int { lock.withLock { fired } }
    func arm(_ value: StorageQuotaFaultPoint, count: Int) { lock.withLock { point = value; remaining = count } }
    func disarm() { lock.withLock { remaining = 0 } }
    func inject(_ value: StorageQuotaFaultPoint) throws {
        let fire = lock.withLock {
            guard value == point, remaining > 0 else { return false }
            remaining -= 1; fired += 1; return true
        }
        if fire { throw InjectedQuotaWriteFailure.persisted }
    }
}

private final class QuotaReleaseHold: @unchecked Sendable {
    private let lock = NSLock(), signal = DispatchSemaphore(value: 0)
    private let point: StorageQuotaFaultPoint
    private var armed = false, entered = false, released = false
    init(_ point: StorageQuotaFaultPoint) { self.point = point }
    func arm() { lock.withLock { armed = true } }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; signal.signal() } } }
    func inject(_ point: StorageQuotaFaultPoint) {
        let hold = lock.withLock {
            guard armed, self.point == point else { return false }
            armed = false; entered = true; return true
        }
        if hold { #expect(signal.wait(timeout: .now() + 10) == .success) }
    }
}

@Suite("App quota write sequencing", .serialized, .timeLimit(.minutes(1)))
struct AppQuotaWriterTests {
    @Test(arguments: [UInt64(0), UInt64(1), UInt64(2)], ["perform", "retire"].flatMap { action in [false, true].map { (action, $0) } })
    func writerRejectsKnownInsufficientCounterRoomBeforeNativeWork(remaining: UInt64, scenario: (String, Bool)) async throws {
        let (action, indexed) = scenario, f = try await boundFixture(), probe = QuotaWriteProbe()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in indexed ? [f.original, f.peer] : [f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) { }
        }
        let file = f.root.appending(path: "quota/storage-quota-v1.json"), original = try String(contentsOf: file, encoding: .utf8)
        let expression = try NSRegularExpression(pattern: #""ledgerGeneration"\s*:\s*[0-9]+"#)
        let range = NSRange(original.startIndex..., in: original)
        try #require(expression.numberOfMatches(in: original, range: range) == 1)
        let fixture = expression.stringByReplacingMatches(in: original, range: range, withTemplate: "\"ledgerGeneration\":\(UInt64.max - remaining)")
        try fixture.write(to: file, atomically: true, encoding: .utf8)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root), writer = AppQuotaWriter(ledger: ledger)
        let before = await ledger.usage(), peerBefore = await ledger.record(scope: "conversation", key: f.peer.id.uuidString)
        let targetBefore = await ledger.record(scope: "conversation", key: f.key), bytes = try Data(contentsOf: file)
        var changed = f.original; changed.title = "New write with enough counter room"; changed.updatedAt = Date(timeIntervalSince1970: 1_500)
        let proposed = changed, data = try JSONEncoder().encode(proposed)
        let allowed = action == "perform" ? remaining >= 2 : !indexed || remaining >= 1
        do {
            if action == "perform" {
                try await writer.perform(scope: "conversation", key: f.key, data: data) {
                    await probe.record("native")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
                }
            } else {
                try await writer.retire(scope: "conversation", key: f.key) { await probe.record("native"); try await f.store.delete(id: f.original.id) }
            }
            #expect(allowed)
        } catch {
            #expect(!allowed)
            #expect(error as? StorageQuotaError == (remaining == 0 ? .corruptLedger : .generationExhausted))
        }
        let repository = try ConversationRepository(databaseURL: f.root.appending(path: "conversations.sqlite3"))
        let saved = try await repository.conversation(id: f.original.id), peer = try await repository.conversation(id: f.peer.id)
        expectNoDifference(saved, !allowed ? f.original : action == "perform" ? proposed : nil)
        expectNoDifference(peer, f.peer)
        #expect(await probe.operations == (allowed ? ["native"] : []))
        let disk = try StorageQuotaLedger.live(dataRoot: f.root), usage = await disk.usage(), memory = await ledger.usage()
        let target = await disk.record(scope: "conversation", key: f.key), peerAfter = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(memory, usage); expectNoDifference(peerAfter, peerBefore); expectNoDifference(usage.reservationCount, 0)
        if !allowed {
            expectNoDifference(usage, before); expectNoDifference(target, targetBefore)
            expectNoDifference(try Data(contentsOf: file), bytes)
        } else if action == "perform" {
            expectNoDifference(target?.generation, indexed ? 2 : 1)
            expectNoDifference(target?.byteCount, Int64(data.count))
            expectNoDifference(usage.ledgerGeneration, .max)
        } else {
            expectNoDifference(target, nil)
            expectNoDifference(usage.ledgerGeneration, indexed ? before.ledgerGeneration + 1 : before.ledgerGeneration)
        }
    }

    @Test(arguments: [UInt64(0), 1, .max - 1, .max], ["perform", "retire"])
    func generationLimitIsReportedWithoutCrashingTheWriter(generation: UInt64, action: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-generation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let outputRoot = ProcessInfo.processInfo.environment["FILICON_QUOTA_GENERATION_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? root.appending(path: "workers")
        let output = outputRoot.appending(path: "\(generation)-\(action)")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let request = QuotaGenerationRequest(root: root.appending(path: "data"), output: output, generation: generation, action: action)
        let input = output.appending(path: "request.json"), log = output.appending(path: "process.log")
        try JSONEncoder().encode(request).write(to: input); try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log); defer { try? handle.close() }
        let process = Process(), exited = QuotaGenerationExit()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", NSStringFromClass(QuotaGenerationProcessWorker.self), Bundle(for: QuotaGenerationProcessWorker.self).bundleURL.path]
        try JSONEncoder().encode(process.arguments).write(to: output.appending(path: "launch.json"))
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "FILICON_QUOTA_GENERATION_REQUEST": input.path]
        for key in ["HOME", "USER", "TMPDIR", "DEVELOPER_DIR", "SDKROOT", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"] {
            if let value = ProcessInfo.processInfo.environment[key] { environment[key] = value }
        }
        process.environment = environment; process.standardOutput = handle; process.standardError = handle
        process.terminationHandler = { _ in exited.finish() }
        try process.run(); defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(15)
        while !exited.finished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(exited.finished, "Quota generation child did not exit")
        try JSONEncoder().encode(["pid": Int(process.processIdentifier), "status": Int(process.terminationStatus), "reason": process.terminationReason.rawValue])
            .write(to: output.appending(path: "exit.json"))
        #expect(process.terminationStatus == 0, Comment(rawValue: "Quota child exited with \(process.terminationStatus); log: \(log.path)"))
        guard process.terminationStatus == 0 else { return }
        let data = try Data(contentsOf: output.appending(path: "response.json"))
        let response = try JSONDecoder().decode(QuotaGenerationResponse.self, from: data)
        #expect(response.pid == process.processIdentifier)
        #expect(response.reservations == 0 && response.peerPreserved && response.sameWriterContinues)
        if action == "perform", generation == .max {
            #expect(response.error == "generationExhausted" && !response.nativeRan)
            #expect(response.generation == .max && response.unchangedOnFailure)
        } else {
            #expect(response.error == nil && response.nativeRan)
            #expect(response.generation == (action == "perform" ? generation + 1 : nil))
        }
    }

    @Test(arguments: [
        ("recovery", StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename), ("recovery", .afterReleasePersist),
        ("reserve", .afterTemporaryWriteBeforeRename), ("reserve", .afterReservationPersist),
        ("commit", .afterTemporaryWriteBeforeRename), ("commit", .afterCommitPersist)
    ], ["none", "before-SQL", "after-SQL"])
    func retirementFencesRecoveryReservationAndDurableCommit(boundary: (String, StorageQuotaFaultPoint), deletionFailure: String) async throws {
        let (stage, point) = boundary, fault = SingleQuotaWriteFault(), hold = QuotaReleaseHold(point)
        let f = try await boundFixture(quotaFaultInjector: { try fault.inject($0); hold.inject($0) })
        let scanGate = QuotaWriteGate(), queuedProbe = QuotaWriteProbe(), retireProbe = QuotaWriteProbe(), probe = QuotaWriteProbe()
        defer { hold.release(); Task { await scanGate.open() }; try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) { }
        }
        let originalCharge = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        if stage == "recovery" {
            await #expect(throws: InjectedQuotaWriteFailure.operation) {
                try await f.writer.perform(scope: "conversation", key: f.key, data: Data([1])) {
                    fault.arm(.afterTemporaryWriteBeforeRename); throw InjectedQuotaWriteFailure.operation
                }
            }
        }
        let scan = Task {
            try await f.writer.reconcile {
                let records = try await conversationInventory(f.store)
                await scanGate.wait(); return records
            }
        }
        defer { scan.cancel() }
        try await waitUntil { await scanGate.entered }
        var changed = f.original
        changed.title = "Accepted before retirement at \(stage) boundary"
        changed.updatedAt = Date(timeIntervalSince1970: 1_400)
        let proposed = changed, data = try JSONEncoder().encode(proposed)
        if stage != "commit" { hold.arm() }
        let first = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("save")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
                if stage == "commit" { hold.arm() }
            }
        }
        defer { first.cancel() }
        try await waitUntil { hold.hasEntered }
        let captured = Task {
            await queuedProbe.start()
            try await f.writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("forbidden-queued")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        defer { captured.cancel() }
        try await waitUntil { await queuedProbe.started }
        try await Task.sleep(for: .milliseconds(30))
        let retirement = Task {
            await retireProbe.start()
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("delete")
                let saved = try await f.store.conversation(id: f.original.id)
                expectNoDifference(saved, stage == "commit" ? proposed : f.original)
                if deletionFailure == "before-SQL" { throw InjectedQuotaWriteFailure.operation }
                try await f.store.delete(id: f.original.id)
                if deletionFailure == "after-SQL" { throw InjectedQuotaWriteFailure.operation }
            }
        }
        defer { retirement.cancel() }
        try await waitUntil { await retireProbe.started }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await probe.operations == (stage == "commit" ? ["save"] : []))
        hold.release()
        if stage == "commit" { try await first.value }
        else { await #expect(throws: CancellationError.self) { try await first.value } }
        await #expect(throws: CancellationError.self) { try await captured.value }
        if deletionFailure == "none" { try await retirement.value }
        else { await #expect(throws: InjectedQuotaWriteFailure.operation) { try await retirement.value } }
        let disk = try StorageQuotaLedger.live(dataRoot: f.root), target = await disk.record(scope: "conversation", key: f.key)
        let peer = await disk.record(scope: "conversation", key: f.peer.id.uuidString), usage = await disk.usage()
        let expectedGeneration: UInt64 = stage == "commit" ? 2 : 1
        expectNoDifference(peer, peerCharge); expectNoDifference(usage.reservationCount, 0)
        expectNoDifference(target?.generation, deletionFailure == "none" ? nil : expectedGeneration)
        expectNoDifference(target?.byteCount, deletionFailure == "none" ? nil : stage == "commit" ? Int64(data.count) : originalCharge.byteCount)
        await #expect(throws: CancellationError.self) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("forbidden-fresh")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        if deletionFailure != "none" {
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("retry-delete"); try await f.store.delete(id: f.original.id)
            }
        }
        await scanGate.open(); _ = try await scan.value
        let reopened = try StorageQuotaLedger.live(dataRoot: f.root), finalTarget = await reopened.record(scope: "conversation", key: f.key)
        let finalPeer = await reopened.record(scope: "conversation", key: f.peer.id.uuidString)
        let finalSaved = try await f.store.conversation(id: f.original.id), savedPeer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(finalTarget, nil); expectNoDifference(finalPeer, peerCharge)
        expectNoDifference(finalSaved, nil); expectNoDifference(savedPeer, f.peer)
        #expect(await reopened.usage().reservationCount == 0)
        let expected = (stage == "commit" ? ["save"] : []) + ["delete"] + (deletionFailure == "none" ? [] : ["retry-delete"])
        #expect(await probe.operations == expected)
    }

    @Test(arguments: [
        ("reserve", StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename), ("reserve", .afterReservationPersist),
        ("commit", .afterTemporaryWriteBeforeRename), ("commit", .afterCommitPersist)
    ], ["none", "during", "already"])
    func reserveCancellationPreventsNewWorkWithoutDroppingDurableCharges(phase: (String, StorageQuotaFaultPoint), cancellation: String) async throws {
        let (stage, point) = phase
        let f = try await boundFixture(), hold = QuotaReleaseHold(point), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { hold.release(); Task { await entry.open() }; try? FileManager.default.removeItem(at: f.root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root, faultInjector: { hold.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger)
        for conversation in [f.original, f.peer] {
            try await writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) { }
        }
        let originalCharge = try #require(await ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        var changed = f.original
        changed.title = "Accepted native save at \(stage) cancellation boundary"
        changed.updatedAt = Date(timeIntervalSince1970: 1_300)
        let proposed = changed, data = try JSONEncoder().encode(proposed)
        if stage == "reserve" { hold.arm() }
        let attempt = Task {
            if cancellation == "already" { await entry.wait(); #expect(Task.isCancelled) }
            try await writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("native")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
                if stage == "commit" { hold.arm() }
            }
        }
        defer { attempt.cancel() }
        if cancellation == "already" {
            try await waitUntil { await entry.entered }
            attempt.cancel(); await entry.open()
        }
        try await waitUntil { hold.hasEntered }
        if cancellation == "during" { attempt.cancel() }
        hold.release()
        let rejected = stage == "reserve" && cancellation == "during"
        if rejected { await #expect(throws: CancellationError.self) { try await attempt.value } }
        else { try await attempt.value }
        let repository = try ConversationRepository(databaseURL: f.root.appending(path: "conversations.sqlite3"))
        let saved = try await repository.conversation(id: f.original.id), peer = try await repository.conversation(id: f.peer.id)
        expectNoDifference(saved, rejected ? f.original : proposed); expectNoDifference(peer, f.peer)
        #expect(await probe.operations == (rejected ? [] : ["native"]))
        let disk = try StorageQuotaLedger.live(dataRoot: f.root), usage = await disk.usage()
        let memory = await ledger.usage(), target = await disk.record(scope: "conversation", key: f.key)
        let preservedPeer = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(memory, usage); expectNoDifference(preservedPeer, peerCharge)
        expectNoDifference(usage.reservationCount, 0); expectNoDifference(usage.recordCount, 2)
        expectNoDifference(target?.generation, rejected ? 1 : 2)
        expectNoDifference(target?.byteCount, rejected ? originalCharge.byteCount : Int64(data.count))
        expectNoDifference(usage.committedBytes, peerCharge.byteCount + (rejected ? originalCharge.byteCount : Int64(data.count)))
        if rejected {
            try await writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("retry")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
            }
            let final = try StorageQuotaLedger.live(dataRoot: f.root), finalRecord = await final.record(scope: "conversation", key: f.key)
            let finalSaved = try await repository.conversation(id: f.original.id)
            expectNoDifference(finalRecord?.generation, 2); expectNoDifference(finalSaved, proposed)
            #expect(await final.usage().reservationCount == 0)
            #expect(await probe.operations == ["retry"])
        }
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterReleasePersist],
        ["perform", "retire"].flatMap { action in ["none", "during", "already"].map { (action, $0) } })
    func recoveredReleaseRechecksCancellationBeforeNativeWork(point: StorageQuotaFaultPoint, scenario: (String, String)) async throws {
        let (action, cancellation) = scenario
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-release-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = SingleQuotaWriteFault(), hold = QuotaReleaseHold(point), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { hold.release(); Task { await entry.open() } }
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0); hold.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger), original = Data([1, 2, 3]), proposed = Data([4, 5, 6, 7, 8])
        try await writer.perform(scope: "conversation", key: "target", data: original) { }
        let peer = try await ledger.reserve(.init(scope: "settings", key: "pending-peer", byteCount: 17, generation: 1))
        let before = await ledger.record(scope: "conversation", key: "target")
        await #expect(throws: InjectedQuotaWriteFailure.operation) {
            try await writer.perform(scope: "conversation", key: "target", data: proposed) {
                fault.arm(.afterTemporaryWriteBeforeRename)
                throw InjectedQuotaWriteFailure.operation
            }
        }
        #expect(fault.count == 1)
        hold.arm()
        let attempt = Task {
            if cancellation == "already" { await entry.wait(); #expect(Task.isCancelled) }
            if action == "retire" {
                try await writer.retire(scope: "conversation", key: "target") { await probe.record("native") }
            } else {
                try await writer.perform(scope: "conversation", key: "target", data: proposed) { await probe.record("native") }
            }
        }
        defer { attempt.cancel() }
        if cancellation == "already" {
            try await waitUntil { await entry.entered }
            attempt.cancel(); await entry.open()
        }
        try await waitUntil { hold.hasEntered }
        if cancellation == "during" { attempt.cancel() }
        hold.release()
        if cancellation == "during" { await #expect(throws: CancellationError.self) { try await attempt.value } }
        else { try await attempt.value }
        let disk = try StorageQuotaLedger.live(dataRoot: root), usage = await disk.usage()
        let memory = await ledger.usage(), target = await disk.record(scope: "conversation", key: "target")
        let ran = cancellation != "during"
        expectNoDifference(memory, usage); expectNoDifference(usage.reservationCount, 1)
        #expect(await probe.operations == (ran ? ["native"] : []))
        if !ran { expectNoDifference(target, before) }
        else { expectNoDifference(target?.generation, action == "retire" ? nil : 2) }
        if !ran {
            if action == "retire" { try await writer.retire(scope: "conversation", key: "target") { await probe.record("retry") } }
            else { try await writer.perform(scope: "conversation", key: "target", data: proposed) { await probe.record("retry") } }
            #expect(await probe.operations == ["retry"])
        }
        let preserved = try await ledger.commit(peer.id)
        #expect(preserved.byteCount == 17)
        let final = try StorageQuotaLedger.live(dataRoot: root), finalUsage = await final.usage()
        let finalTarget = await final.record(scope: "conversation", key: "target")
        expectNoDifference(finalUsage.reservationCount, 0)
        expectNoDifference(finalTarget?.generation, action == "retire" ? nil : 2)
    }

    @Test(arguments: ["released", "expired"])
    func staleReleaseTokenPreservesAnotherWritersReservation(staleState: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-release-peer-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = SingleQuotaWriteFault(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open() } }
        let now = Date(timeIntervalSince1970: 10_000)
        let ledger = try StorageQuotaLedger.live(dataRoot: root, clock: { now }, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger), other = AppQuotaWriter(ledger: ledger)
        try await writer.perform(scope: "conversation", key: "target", data: Data([1])) { }
        await #expect(throws: InjectedQuotaWriteFailure.operation) {
            try await writer.perform(scope: "conversation", key: "target", data: Data([2])) {
                fault.arm(staleState == "released" ? .afterReleasePersist : .afterTemporaryWriteBeforeRename)
                throw InjectedQuotaWriteFailure.operation
            }
        }
        if staleState == "expired" { _ = try await ledger.reconcile(now: now.addingTimeInterval(3_600)) }
        let peer = Task {
            try await other.perform(scope: "conversation", key: "target", data: Data([3, 4])) {
                await probe.record("peer"); await gate.wait()
            }
        }
        defer { peer.cancel() }
        try await waitUntil { await gate.entered }
        await #expect(throws: StorageQuotaError.reservationConflict) {
            try await writer.perform(scope: "conversation", key: "target", data: Data([5])) { await probe.record("forbidden") }
        }
        let disk = try StorageQuotaLedger.live(dataRoot: root, clock: { now })
        #expect(await disk.usage().reservationCount == 1)
        #expect(await probe.operations == ["peer"])
        await gate.open(); try await peer.value
        try await writer.perform(scope: "conversation", key: "target", data: Data([5])) { await probe.record("retry") }
        let final = try StorageQuotaLedger.live(dataRoot: root, clock: { now })
        let record = await final.record(scope: "conversation", key: "target")
        expectNoDifference(record?.generation, 3); expectNoDifference(record?.byteCount, 1)
        #expect(await final.usage().reservationCount == 0)
        #expect(await probe.operations == ["peer", "retry"])
    }

    @Test(arguments: ["pre-once", "pre-twice", "post"], ["perform", "retire", "queued"])
    func failedReleaseRemainsRecoverableByTheSameWriter(failure: String, recovery: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-pending-release-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = QuotaReleaseFault(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: { try fault.inject($0) })
        let writer = AppQuotaWriter(ledger: ledger), original = Data(repeating: 42, count: 7), proposed = Data(repeating: 43, count: 13)
        try await writer.perform(scope: "conversation", key: "target", data: original) { }
        let peer = try await ledger.reserve(.init(scope: "settings", key: "keep", byteCount: 17, generation: 1))
        let peerRecord = try await ledger.commit(peer.id)
        let peerPending = try await ledger.reserve(.init(scope: "settings", key: "pending-peer", byteCount: 23, generation: 1))
        let initialRecord = await ledger.record(scope: "conversation", key: "target")
        let point: StorageQuotaFaultPoint = failure == "post" ? .afterReleasePersist : .afterTemporaryWriteBeforeRename
        let count = failure == "pre-twice" ? 2 : 1
        let first = Task {
            try await writer.perform(scope: "conversation", key: "target", data: proposed) {
                await probe.record("failed")
                fault.arm(point, count: count)
                if recovery == "queued" { await gate.wait() }
                throw AttachmentStoreError.sourceChanged(filename: "source.txt")
            }
        }
        var queued: Task<Void, any Error>?
        if recovery == "queued" {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await gate.entered)
            queued = Task {
                await probe.start()
                try await writer.perform(scope: "conversation", key: "target", data: proposed) { await probe.record("retry") }
            }
            while !(await probe.started), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(30))
            #expect(await probe.operations == ["failed"])
            await gate.open()
        }
        await #expect(throws: AttachmentStoreError.sourceChanged(filename: "source.txt")) { _ = try await first.value }
        if recovery != "queued" {
            let disk = try StorageQuotaLedger.live(dataRoot: root), usage = await disk.usage()
            let memory = await ledger.usage(), target = await disk.record(scope: "conversation", key: "target")
            expectNoDifference(memory, usage); expectNoDifference(target, initialRecord)
            expectNoDifference(usage.reservationCount, failure == "post" ? 1 : 2)
        }
        if failure == "pre-twice" {
            if let queued {
                await #expect(throws: InjectedQuotaWriteFailure.persisted) { try await queued.value }
            } else if recovery == "retire" {
                await #expect(throws: InjectedQuotaWriteFailure.persisted) {
                    try await writer.retire(scope: "conversation", key: "target") { await probe.record("forbidden") }
                }
            } else {
                await #expect(throws: InjectedQuotaWriteFailure.persisted) {
                    try await writer.perform(scope: "conversation", key: "target", data: proposed) { await probe.record("forbidden") }
                }
            }
            #expect(await probe.operations == ["failed"])
        }
        do {
            if recovery == "retire" {
                try await writer.retire(scope: "conversation", key: "target") { await probe.record("retired") }
            } else if let queued, failure != "pre-twice" { try await queued.value }
            else { try await writer.perform(scope: "conversation", key: "target", data: proposed) { await probe.record("retry") } }
        } catch { Issue.record("Same writer could not recover its own failed release: \(error)") }
        let reopened = try StorageQuotaLedger.live(dataRoot: root), usage = await reopened.usage()
        let memory = await ledger.usage(), target = await reopened.record(scope: "conversation", key: "target")
        let preserved = await reopened.record(scope: "settings", key: "keep")
        expectNoDifference(memory, usage); expectNoDifference(usage.reservationCount, 1)
        expectNoDifference(preserved, peerRecord)
        expectNoDifference(target?.generation, recovery == "retire" ? nil : 2)
        expectNoDifference(target?.byteCount, recovery == "retire" ? nil : Int64(proposed.count))
        #expect(await probe.operations == ["failed", recovery == "retire" ? "retired" : "retry"])
        #expect(fault.count == count)
        fault.disarm()
        let surviving = try await ledger.commit(peerPending.id)
        #expect(surviving.byteCount == 23)
        let final = try StorageQuotaLedger.live(dataRoot: root)
        #expect(await final.usage().reservationCount == 0)
    }

    @Test(arguments: [AttachmentStoreFaultPoint.afterSourceChunkCopy, .beforeTemporaryInstall],
        ["empty", "owned", "quarantined"].flatMap { state in ["rewrite", "truncate"].map { (state, $0) } })
    func sourceChangeReleasesOnlyTheWritersReservation(point: AttachmentStoreFaultPoint, scenario: (String, String)) async throws {
        let (state, mutation) = scenario
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-source-quota-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let peer = try await ledger.reserve(.init(scope: "settings", key: "keep", byteCount: 17, generation: 1))
        let peerRecord = try await ledger.commit(peer.id), beforeQuota = await ledger.usage()
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1), source = root.appending(path: "source.txt")
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), marker = root.appending(path: "mutated")
        try bytes.write(to: source)
        let cas = root.appending(path: "attachments"), database = root.appending(path: "attachments.sqlite")
        let store = AttachmentStore(rootURL: cas), references = try AttachmentReferenceRepository(databaseURL: database)
        let normal = AttachmentLifecycle(store: store, references: references)
        if state != "empty" {
            let staged = try await normal.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "existing.txt"))
            if state == "owned" { _ = try await normal.commit(staged, to: AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())) }
            else { try await normal.abort(staged) }
        }
        let beforeBlobs = try await references.blobs(), beforeUsage = try await references.usage(), beforeInventory = try await store.inventory()
        let changing = AttachmentStore(rootURL: cas, faultInjector: { event in
            guard event == point, !FileManager.default.fileExists(atPath: marker.path) else { return }
            try Data().write(to: marker)
            let handle = try FileHandle(forWritingTo: source); defer { try? handle.close() }
            if mutation == "truncate" { try handle.truncate(atOffset: UInt64(bytes.count / 2)) }
            else { try handle.write(contentsOf: Data(repeating: 43, count: bytes.count)) }
            try handle.synchronize()
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: source.path)
        })
        let incoming = AttachmentLifecycle(store: changing, references: references)
        var unexpected: StagedAttachment?
        do {
            unexpected = try await writer.perform(scope: "attachment-source", key: "incoming", data: bytes) { try await incoming.stage(fileURL: source) }
            Issue.record("Changed source committed a quota record")
        } catch { #expect(error as? AttachmentStoreError == .sourceChanged(filename: "source.txt")) }
        let reopened = try StorageQuotaLedger.live(dataRoot: root), quota = await reopened.usage()
        let memoryQuota = await ledger.usage(), preservedPeer = await reopened.record(scope: "settings", key: "keep")
        let failedRecord = await reopened.record(scope: "attachment-source", key: "incoming")
        expectNoDifference(memoryQuota, quota)
        expectNoDifference(quota.reservationCount, 0); expectNoDifference(quota.recordCount, 1)
        expectNoDifference(quota.committedBytes, beforeQuota.committedBytes); expectNoDifference(quota.projectedBytes, beforeQuota.projectedBytes)
        expectNoDifference(preservedPeer, peerRecord)
        expectNoDifference(failedRecord, nil)
        let diskReferences = try AttachmentReferenceRepository(databaseURL: database)
        #expect(try await diskReferences.blobs() == beforeBlobs)
        #expect(try await diskReferences.uploads().isEmpty)
        #expect(try await diskReferences.usage() == beforeUsage)
        #expect(try await store.inventory() == beforeInventory)
        if let unexpected { try await normal.abort(unexpected); try await ledger.remove(scope: "attachment-source", key: "incoming") }
        try bytes.write(to: source, options: .atomic)
        let retry = try await writer.perform(scope: "attachment-source", key: "incoming", data: bytes) { try await normal.stage(fileURL: source) }
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        _ = try await normal.commit(retry, to: owner)
        #expect(try await normal.data(for: retry.metadata, owner: owner) == bytes)
        let final = try StorageQuotaLedger.live(dataRoot: root), usage = await final.usage()
        let finalPeer = await final.record(scope: "settings", key: "keep"), finalRecord = await final.record(scope: "attachment-source", key: "incoming")
        expectNoDifference(usage.reservationCount, 0); expectNoDifference(usage.recordCount, 2)
        expectNoDifference(finalPeer, peerRecord)
        expectNoDifference(finalRecord?.generation, 1)
        #expect(try await diskReferences.referenceCount(blobID: id) == (state == "owned" ? 2 : 1))
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["reserve", "commit"], [false, true])
    func nativePersistenceFailureLeavesSameWriterRetryable(phase: String, persisted: Bool) async throws {
        let fault = SingleQuotaWriteFault(), probe = QuotaWriteProbe()
        let f = try await boundFixture(quotaFaultInjector: { try fault.inject($0) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let repository = try ConversationRepository(databaseURL: f.root.appending(path: "conversations.sqlite3"))
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let charged = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        let before = await f.ledger.usage()
        let file = f.root.appending(path: "quota/storage-quota-v1.json"), originalBytes = try Data(contentsOf: file)
        var proposed = f.original
        proposed.title = "Same writer retry after quota failure"
        proposed.updatedAt = Date(timeIntervalSince1970: 1_200)
        let expected = proposed, data = try JSONEncoder().encode(proposed)
        let point: StorageQuotaFaultPoint = !persisted ? .afterTemporaryWriteBeforeRename
            : phase == "reserve" ? .afterReservationPersist : .afterCommitPersist
        if phase == "reserve" { fault.arm(point) }
        await #expect(throws: InjectedQuotaWriteFailure.persisted) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: data) {
                await probe.record("first")
                try await f.store.upsert(expected, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                    historyComplete: true, expectedBinding: f.binding)
                if phase == "commit" { fault.arm(point) }
            }
        }
        expectNoDifference(fault.count, 1); expectNoDifference(fault.point, point)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let liveUsage = await f.ledger.usage(), diskUsage = await disk.usage()
        let record = await disk.record(scope: "conversation", key: f.key)
        let peerRecord = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        let committed = phase == "commit" && persisted
        expectNoDifference(liveUsage, diskUsage)
        expectNoDifference(diskUsage.reservationCount, 0)
        expectNoDifference(record?.generation, committed ? 2 : 1)
        expectNoDifference(record?.byteCount, committed ? Int64(data.count) : charged.byteCount)
        expectNoDifference(peerRecord, peerCharge)
        expectNoDifference(diskUsage.ledgerGeneration, before.ledgerGeneration + (!persisted && phase == "reserve" ? 0 : 2))
        if !persisted && phase == "reserve" { expectNoDifference(try Data(contentsOf: file), originalBytes) }
        let saved = try #require(try await repository.conversation(id: f.original.id))
        let peer = try #require(try await repository.conversation(id: f.peer.id))
        expectNoDifference(saved, phase == "commit" ? expected : f.original)
        expectNoDifference(peer, f.peer)
        let firstOperations = await probe.operations
        expectNoDifference(firstOperations, phase == "commit" ? ["first"] : [])
        try await f.writer.perform(scope: "conversation", key: f.key, data: data) {
            await probe.record("retry")
            try await f.store.upsert(expected, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                historyComplete: true, expectedBinding: f.binding)
        }
        let final = try StorageQuotaLedger.live(dataRoot: f.root)
        let finalDisk = await final.usage(), finalMemory = await f.ledger.usage()
        let finalRecord = await final.record(scope: "conversation", key: f.key)
        let finalPeer = await final.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(finalMemory, finalDisk)
        expectNoDifference(finalDisk.reservationCount, 0)
        expectNoDifference(finalRecord?.generation, committed ? 3 : 2)
        expectNoDifference(finalRecord?.byteCount, Int64(data.count))
        expectNoDifference(finalPeer, peerCharge)
        let finalSaved = try #require(try await repository.conversation(id: f.original.id))
        let finalSavedPeer = try #require(try await repository.conversation(id: f.peer.id))
        expectNoDifference(finalSaved, expected); expectNoDifference(finalSavedPeer, f.peer)
        let operations = await probe.operations
        expectNoDifference(operations, phase == "commit" ? ["first", "retry"] : ["retry"])
    }

    private struct BoundFixture {
        let root: URL
        let ledger: StorageQuotaLedger
        let writer: AppQuotaWriter
        let store: ConversationStore
        let original: Conversation
        let peer: Conversation
        let binding: DirectConversationAgentBinding
        let runID: UUID
        let acceptedReview: TranscriptCard
        var key: String { original.id.uuidString }
    }

    private func boundFixture(quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> BoundFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-queued-binding-\(UUID())")
        let ledger = try StorageQuotaLedger.live(dataRoot: root, faultInjector: quotaFaultInjector), writer = AppQuotaWriter(ledger: ledger)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let binding = DirectConversationAgentBinding(accountID: "original-account", agentID: UUID())
        let completedReview = TranscriptCard(lifecycle: .approved, createdAt: date, updatedAt: date,
            payload: .autoReview(.init(reviewID: "first-completed-review", title: "First accepted decision")))
        var accepted = TranscriptCard(lifecycle: .running, createdAt: date.addingTimeInterval(20),
            updatedAt: date.addingTimeInterval(20), payload: .autoReview(.init(reviewID: "queued-review", title: "Queued decision")))
        let run = ChatMessage(role: .assistant, text: "", createdAt: date.addingTimeInterval(19), deliveryStatus: .streaming,
            toolActivities: [.init(id: "queued-settings", name: "update_state")])
        var original = Conversation(title: "Original owner", messages: (0..<8).map {
            ChatMessage(role: .user, text: "Earlier accepted history \($0)", createdAt: date.addingTimeInterval(Double($0)))
        } + [
            .init(role: .user, text: "First completed human input", createdAt: date.addingTimeInterval(15)),
            .init(role: .assistant, text: "First completed result", createdAt: date.addingTimeInterval(16)),
            .init(role: .assistant, text: "", createdAt: date.addingTimeInterval(17), transcriptCards: [completedReview]),
            .init(role: .user, text: "Second accepted human input", createdAt: date.addingTimeInterval(18)),
            run,
            .init(role: .assistant, text: "", createdAt: date.addingTimeInterval(20), transcriptCards: [accepted])
        ], updatedAt: date.addingTimeInterval(20))
        original.agentBinding = binding
        DirectMessageAddressing.assignMissing(in: &original)
        var peer = Conversation(title: "Unrelated owner", messages: [
            .init(role: .user, text: "Never replace unrelated history", createdAt: date)
        ], updatedAt: date)
        peer.agentBinding = .init(accountID: binding.accountID, agentID: UUID())
        try await store.save([original, peer], activityAt: date)
        accepted.lifecycle = .approved
        return .init(root: root, ledger: ledger, writer: writer, store: store, original: original, peer: peer,
            binding: binding, runID: run.id, acceptedReview: accepted)
    }

    private func holdOriginalWrite(_ f: BoundFixture, gate: QuotaWriteGate) -> Task<Void, any Error> {
        Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                // Hold a real reservation after its SQL write but before its
                // quota commit, allowing the next call to queue naturally.
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                    historyComplete: true)
                await gate.wait()
            }
        }
    }

    private func completedProposal(_ f: BoundFixture, historyComplete: Bool) -> Conversation {
        var proposed = f.original
        let ri = proposed.messages.firstIndex { $0.id == f.runID }!
        proposed.messages[ri].deliveryStatus = .succeeded
        proposed.messages[ri].toolActivities[0].status = .succeeded
        proposed.messages[ri].toolActivities[0].result = "Original queued write completed"
        let ci = proposed.messages.firstIndex { $0.transcriptCards.contains { $0.id == f.acceptedReview.id } }!
        proposed.messages[ci].transcriptCards = [f.acceptedReview]
        if !historyComplete { proposed.messages = Array(proposed.messages.suffix(3)) }
        proposed.messages.append(.init(role: .assistant, text: "ORIGINAL_QUEUED_REPLY", createdAt: Date(timeIntervalSince1970: 1_100)))
        proposed.updatedAt = Date(timeIntervalSince1970: 1_100)
        return proposed
    }

    private func waitUntil(_ predicate: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CancellationError()
    }

    @Test(arguments: [false, true])
    func liveReadersPreserveQuotaFinalizationAfterCanonicalMessageDeletion(lateFailure: Bool) async throws {
        let hold = QuotaWriterRenameHold(), fault = SingleQuotaWriteFault()
        defer { hold.release() }
        let f = try await boundFixture(quotaFaultInjector: { point in hold.inject(point); try fault.inject(point) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        let repository = try ConversationRepository(databaseURL: f.root.appending(path: "conversations.sqlite3"))
        try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
        }
        var deleted = f.original
        let victim = try #require(deleted.messages.first(where: { $0.role == .user })?.id)
        _ = deleted.deleteMessage(id: victim)
        deleted.updatedAt = Date(timeIntervalSince1970: 1_200)
        let run = try #require(deleted.messages.firstIndex(where: { $0.id == f.runID }))
        deleted.messages[run].deliveryStatus = .cancelled
        let expected = deleted, bytes = try JSONEncoder().encode(deleted), probe = QuotaWriteProbe()
        let saving = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: bytes) {
                await probe.record("native-delete")
                try await f.store.upsert(expected, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                    historyComplete: true, expectedBinding: f.binding)
                if lateFailure { fault.arm(.afterCommitPersist) }
                hold.arm()
                return victim
            }
        }
        try await waitUntil { hold.hasEntered }
        let canonicalWhileHeld = try #require(try await repository.conversation(id: f.original.id))
        expectNoDifference(canonicalWhileHeld, expected)
        for _ in 0..<8 {
            let reader = try StorageQuotaLedger.live(dataRoot: f.root)
            let snapshot = await reader.usage(), record = await reader.record(scope: "conversation", key: f.key)
            expectNoDifference(snapshot.reservationCount, 1)
            expectNoDifference(record?.generation, 1)
        }
        hold.release()
        switch await saving.result {
        case .success(let removed):
            #expect(!lateFailure)
            expectNoDifference(removed, victim)
        case .failure(let error):
            #expect(lateFailure)
            expectNoDifference(error as? InjectedQuotaWriteFailure, .persisted)
        }
        let reopened = try StorageQuotaLedger.live(dataRoot: f.root)
        let durable = await reopened.usage(), memory = await f.ledger.usage()
        expectNoDifference(durable, memory)
        expectNoDifference(durable.reservationCount, 0)
        expectNoDifference(durable.committedBytes, Int64(bytes.count))
        let record = await reopened.record(scope: "conversation", key: f.key)
        expectNoDifference(record?.generation, 2)
        let canonical = try #require(try await repository.conversation(id: f.original.id))
        let peer = try #require(try await repository.conversation(id: f.peer.id))
        expectNoDifference(canonical, expected)
        expectNoDifference(peer, f.peer)
        let operations = await probe.operations
        expectNoDifference(operations, ["native-delete"])
    }

    @Test(arguments: [false, true])
    func sameConversationWritesWaitForCommitOrFailure(firstFails: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-sequence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        let writer = AppQuotaWriter(ledger: ledger), store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_000)
        let human = ChatMessage(role: .user, text: "Accepted human input", createdAt: date)
        let review = ChatMessage(role: .assistant, text: "", createdAt: date, transcriptCards: [
            .init(lifecycle: .approved, createdAt: date, updatedAt: date,
                payload: .autoReview(.init(reviewID: "accepted-review", title: "Accepted settings")))
        ])
        let run = ChatMessage(role: .assistant, text: "", createdAt: date, deliveryStatus: .streaming,
            toolActivities: [.init(id: "settings", name: "update_state")])
        let pending = Conversation(title: "Renamed during settings save", messages: [human, review, run], updatedAt: date)
        var complete = pending
        complete.messages[2].deliveryStatus = .succeeded
        complete.messages[2].toolActivities[0].status = .succeeded
        complete.messages[2].toolActivities[0].result = "Saved"
        let final = complete, key = pending.id.uuidString
        let first = Task {
            try await writer.perform(scope: "conversation", key: key, data: JSONEncoder().encode(pending)) {
                await gate.wait()
                if firstFails { throw CocoaError(.fileWriteUnknown) }
                try await store.upsert(pending, replacingLoadedMessageIDs: [], historyComplete: true)
                await probe.record("rename")
            }
        }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let second = Task {
            await probe.start()
            do {
                try await writer.perform(scope: "conversation", key: key, data: JSONEncoder().encode(final)) {
                    try await store.upsert(final, replacingLoadedMessageIDs: Set(pending.messages.map(\.id)), historyComplete: true)
                    await probe.record("finish")
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { second.cancel() }
        try await waitUntil { await probe.started }
        // The first operation is genuinely suspended with a durable quota
        // reservation. A later completion must queue instead of conflicting.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        await gate.open()
        if firstFails { await #expect(throws: CocoaError.self) { try await first.value } }
        else { try await first.value }
        try await second.value
        let saved = try await store.conversation(id: pending.id), operations = await probe.operations
        expectNoDifference(saved, final)
        expectNoDifference(operations, firstFails ? ["finish"] : ["rename", "finish"])
        let record = await ledger.record(scope: "conversation", key: key), usage = await ledger.usage()
        expectNoDifference(record?.generation, firstFails ? 1 : 2)
        expectNoDifference(record?.byteCount, Int64(try JSONEncoder().encode(final).count))
        expectNoDifference(usage.reservationCount, 0)
        let replica = try await store.subscribeTranscript(conversationID: pending.id)
        expectNoDifference(replica.snapshot.messages, final.messages)
    }

    @Test func differentRecordsDoNotWaitForAnUnrelatedWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-independent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger), gate = QuotaWriteGate()
        let first = Task { try await writer.perform(scope: "conversation", key: "first", data: Data([1])) { await gate.wait() } }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        try await writer.perform(scope: "conversation", key: "other", data: Data([2])) {}
        let other = await ledger.record(scope: "conversation", key: "other"), waiting = await ledger.usage()
        expectNoDifference(other?.generation, 1); expectNoDifference(waiting.reservationCount, 1)
        await gate.open(); try await first.value
        let settled = await ledger.usage(); expectNoDifference(settled.reservationCount, 0)
    }

    @Test func cancelledQueuedWriteDoesNotRunOrBlockTheFollowingWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-cancelled-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        let first = Task { try await writer.perform(scope: "conversation", key: "same", data: Data([1])) { await gate.wait() } }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let cancelled = Task {
            await probe.start()
            try await writer.perform(scope: "conversation", key: "same", data: Data([2])) { await probe.record("cancelled") }
        }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100)); cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let next = Task {
            try await writer.perform(scope: "conversation", key: "same", data: Data([3])) { await probe.record("next") }
        }
        defer { next.cancel() }
        await gate.open(); try await first.value; try await next.value
        let operations = await probe.operations, record = await ledger.record(scope: "conversation", key: "same")
        let usage = await ledger.usage()
        expectNoDifference(operations, ["next"]); expectNoDifference(record?.generation, 2)
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func alreadyCancelledTurnCanPersistItsNativeTerminalCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-quota-terminal-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try StorageQuotaLedger.live(dataRoot: root), writer = AppQuotaWriter(ledger: ledger)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json")), gate = QuotaWriteGate()
        let date = Date(timeIntervalSince1970: 1_000)
        let original = Conversation(messages: [.init(role: .user, text: "Keep accepted input", createdAt: date),
            .init(role: .assistant, text: "", createdAt: date, deliveryStatus: .streaming,
                toolActivities: [.init(id: "settings", name: "update_state")])], updatedAt: date)
        try await store.save([original])
        var retired = original
        retired.messages[1].deliveryStatus = .cancelled
        retired.messages[1].toolActivities[0].status = .failed
        retired.messages[1].toolActivities[0].result = "Cancelled"
        let terminal = retired
        let cleanup = Task {
            await gate.wait()
            #expect(Task.isCancelled)
            try await writer.perform(scope: "conversation", key: original.id.uuidString, data: JSONEncoder().encode(terminal)) {
                try await store.upsert(terminal, replacingLoadedMessageIDs: Set(original.messages.map(\.id)), historyComplete: true)
            }
        }
        defer { cleanup.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        cleanup.cancel(); await gate.open()
        try await cleanup.value
        let saved = try await store.conversation(id: original.id), usage = await ledger.usage()
        expectNoDifference(saved, terminal); expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["turn-ABA", "account-ABA", "binding-ABA", "account-binding-ABA", "hidden-ABA", "other-chat", "unchanged"], [false, true])
    func queuedBoundWriteKeepsItsOriginalCommitFence(mutation: String, historyComplete: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let account = AgentWorkflowExecutionScope(), turn = AgentWorkflowExecutionScope()
        let originalLease = try turn.capture(inheriting: account.capture())
        let bindingLease = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID,
            agentID: f.binding.agentID, conversationID: f.original.id)
        defer { bindingLease.close() }
        let expectedComplete = completedProposal(f, historyComplete: true)
        var window = expectedComplete
        if !historyComplete { window.messages = Array(window.messages.suffix(4)) }
        let proposed = window, loaded = Set(proposed.messages.map(\.id))
        let queued = Task {
            await probe.start()
            do {
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.record("original-attempt")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: loaded, historyComplete: historyComplete,
                        expectedBinding: f.binding, bindingLease: bindingLease, commit: { try originalLease.commit($0) })
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { queued.cancel() }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        var peer = f.peer
        switch mutation {
        case "turn-ABA": turn.invalidate(); _ = try turn.capture(inheriting: account.capture())
        case "account-ABA": account.suspend(); account.resume(); _ = try account.capture()
        case "binding-ABA", "account-binding-ABA", "hidden-ABA":
            var changed = f.original
            if mutation == "binding-ABA" { changed.agentBinding = nil }
            else if mutation == "hidden-ABA" { changed.hiddenAt = Date(timeIntervalSince1970: 1_050) }
            else { changed.agentBinding = .init(accountID: "different-account", agentID: f.binding.agentID) }
            try await f.store.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true)
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
        case "other-chat":
            peer.title = "Unrelated chat renamed while queued"
            try await f.store.upsert(peer, replacingLoadedMessageIDs: [], historyComplete: true)
        default: break
        }
        let revoked = !["other-chat", "unchanged"].contains(mutation)
        expectNoDifference(originalLease.isActive && bindingLease.isActive, !revoked)
        let before = try await f.store.conversation(id: f.original.id), readBefore = try await f.store.unreadState(conversationID: f.original.id)
        await gate.open(); try await first.value
        if revoked { await #expect(throws: CancellationError.self) { try await queued.value } }
        else { try await queued.value }
        let after = try await f.store.conversation(id: f.original.id), operations = await probe.operations
        let record = await f.ledger.record(scope: "conversation", key: f.key), usage = await f.ledger.usage()
        expectNoDifference(operations, ["original-attempt"])
        expectNoDifference(record?.generation, revoked ? 1 : 2); expectNoDifference(usage.reservationCount, 0)
        if revoked {
            expectNoDifference(after, before)
            let readAfter = try await f.store.unreadState(conversationID: f.original.id)
            expectNoDifference(readAfter, readBefore)
        } else { expectNoDifference(after, expectedComplete) }
        let unchangedPeer = try await f.store.conversation(id: peer.id)
        expectNoDifference(unchangedPeer, peer)
        try await freshBoundSave(f, preserving: try #require(after), account: account)
        expectNoDifference(originalLease.isActive && bindingLease.isActive, !revoked)
    }

    @Test(arguments: ["unchanged", "binding-ABA", "account-ABA"], [false, true])
    func alreadyCancelledQueuedModelWriteCannotBorrowCleanupAdmission(mutation: String, historyComplete: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open(); await entry.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let account = AgentWorkflowExecutionScope(), turn = AgentWorkflowExecutionScope()
        let originalLease = try turn.capture(inheriting: account.capture())
        let bindingLease = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID,
            agentID: f.binding.agentID, conversationID: f.original.id)
        defer { bindingLease.close() }
        let proposed = completedProposal(f, historyComplete: historyComplete)
        let queued = Task {
            await entry.wait()
            #expect(Task.isCancelled)
            await probe.start()
            do {
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.record("cancelled-model-attempt")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(proposed.messages.map(\.id)),
                        historyComplete: historyComplete, expectedBinding: f.binding, bindingLease: bindingLease,
                        commit: { try originalLease.commit($0) })
                }
                await probe.finish()
            } catch { await probe.finish(); throw error }
        }
        defer { queued.cancel() }
        try await waitUntil { await entry.entered }
        queued.cancel(); await entry.open()
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !probe.finished)
        if mutation == "binding-ABA" {
            var changed = f.original; changed.agentBinding = nil
            try await f.store.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true)
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
        } else if mutation == "account-ABA" { account.suspend(); account.resume() }
        let before = try await f.store.conversation(id: f.original.id), readBefore = try await f.store.unreadState(conversationID: f.original.id)
        await gate.open(); try await first.value
        await #expect(throws: CancellationError.self) { try await queued.value }
        let saved = try await f.store.conversation(id: f.original.id), readAfter = try await f.store.unreadState(conversationID: f.original.id)
        let operations = await probe.operations, record = await f.ledger.record(scope: "conversation", key: f.key)
        let usage = await f.ledger.usage()
        expectNoDifference(saved, before); expectNoDifference(readAfter, readBefore)
        expectNoDifference(operations, ["cancelled-model-attempt"])
        expectNoDifference(record?.generation, 1); expectNoDifference(usage.reservationCount, 0)
        let peer = try await f.store.conversation(id: f.peer.id); expectNoDifference(peer, f.peer)
        try await freshBoundSave(f, preserving: try #require(saved), account: account)
    }

    private func freshBoundSave(_ f: BoundFixture, preserving previous: Conversation, account: AgentWorkflowExecutionScope) async throws {
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture(inheriting: account.capture())
        let binding = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID, agentID: f.binding.agentID,
            conversationID: f.original.id)
        defer { binding.close() }
        var fresh = previous
        fresh.messages.append(.init(role: .assistant, text: "FRESH_BOUND_SAVE", createdAt: Date(timeIntervalSince1970: 1_200)))
        fresh.updatedAt = Date(timeIntervalSince1970: 1_200)
        let request = fresh
        try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(request)) {
            try await f.store.upsert(request, replacingLoadedMessageIDs: Set(previous.messages.map(\.id)), historyComplete: true,
                expectedBinding: f.binding, bindingLease: binding, commit: { try lease.commit($0) })
        }
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(saved, request); expectNoDifference(replica.snapshot.messages, request.messages)
        let usage = await f.ledger.usage(); expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["same-owner", "binding-changed", "newer-terminal", "missing-chat"])
    func queuedNativeCleanupOnlyRetiresItsOriginalDurableRows(mutation: String) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), entry = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { Task { await gate.open(); await entry.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = holdOriginalWrite(f, gate: gate)
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let cleanup = Task {
            await entry.wait()
            #expect(Task.isCancelled)
            await probe.start()
            return try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                await probe.record("native-cleanup")
                return try await f.store.retireActivityAcknowledgment(conversationID: f.original.id, runID: f.runID,
                    expectedBinding: f.binding, reviewIDs: ["queued-review"], approvedReviewCards: [f.acceptedReview])
            }
        }
        defer { cleanup.cancel() }
        try await waitUntil { await entry.entered }
        cleanup.cancel(); await entry.open()
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        var latest = f.original
        latest.messages.append(.init(role: .user, text: "New accepted input after cleanup queued", createdAt: Date(timeIntervalSince1970: 1_150)))
        latest.messages.append(.init(role: .assistant, text: "", createdAt: Date(timeIntervalSince1970: 1_151), transcriptCards: [
            .init(lifecycle: .waiting, createdAt: Date(timeIntervalSince1970: 1_151), updatedAt: Date(timeIntervalSince1970: 1_151),
                payload: .autoReview(.init(reviewID: "unrelated-review", title: "Unrelated new pending")))
        ]))
        latest.messages[0].reactions = [.init(emoji: "👍", actorID: "human")]
        let ri = try #require(latest.messages.firstIndex { $0.id == f.runID })
        let ci = try #require(latest.messages.firstIndex { $0.transcriptCards.contains { $0.id == f.acceptedReview.id } })
        if mutation == "binding-changed" { latest.agentBinding = .init(accountID: "different-account", agentID: f.binding.agentID) }
        if mutation == "newer-terminal" {
            latest.messages[ri].deliveryStatus = .succeeded
            latest.messages[ri].toolActivities[0].status = .succeeded
            latest.messages[ri].toolActivities[0].result = "Already completed while cleanup queued"
            latest.messages[ci].transcriptCards[0].lifecycle = .denied
            latest.messages[ci].transcriptCards[0].updatedAt = Date(timeIntervalSince1970: 1_149)
        }
        if mutation == "missing-chat" { try await f.store.delete(id: f.original.id) }
        else { try await f.store.upsert(latest, replacingLoadedMessageIDs: [], historyComplete: true) }
        let readBefore = try await f.store.unreadState(conversationID: f.original.id)
        var expected: Conversation? = mutation == "missing-chat" ? nil : latest
        if mutation == "same-owner" {
            expected?.messages[ri].deliveryStatus = .cancelled
            expected?.messages[ri].toolActivities[0].status = .failed
            expected?.messages[ri].toolActivities[0].result = "Cancelled"
            expected?.messages[ci].transcriptCards[0].lifecycle = .approved
        }
        await gate.open(); try await first.value
        let result = try await cleanup.value
        expectNoDifference(result, ["binding-changed", "missing-chat"].contains(mutation) ? nil : expected)
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), peer = try await reopened.conversation(id: f.peer.id)
        let readAfter = try await reopened.unreadState(conversationID: f.original.id), operations = await probe.operations
        let usage = await f.ledger.usage()
        expectNoDifference(saved, expected); expectNoDifference(peer, f.peer); expectNoDifference(readAfter, readBefore)
        expectNoDifference(operations, ["native-cleanup"]); expectNoDifference(usage.reservationCount, 0)
        if let expected {
            let replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
            expectNoDifference(replica.snapshot.messages, expected.messages)
        }
    }

    @Test(arguments: [1, 2, 3], [false, true])
    func severalQueuedWritesKeepOrderWhenAWaiterIsCancelled(cancelledIndex: Int, firstFails: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), probe = QueuedQuotaWriteProbe()
        defer { Task { await gate.open() }; try? FileManager.default.removeItem(at: f.root) }
        let first = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
                await probe.execute(0); await gate.wait()
                if firstFails { throw InjectedQuotaWriteFailure.operation }
            }
        }
        defer { first.cancel() }
        try await waitUntil { await gate.entered }
        let account = AgentWorkflowExecutionScope(), lease = try account.capture()
        let binding = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID, agentID: f.binding.agentID,
            conversationID: f.original.id)
        defer { binding.close() }
        let ri = try #require(f.original.messages.firstIndex { $0.id == f.runID })
        let ci = try #require(f.original.messages.firstIndex { $0.transcriptCards.contains { $0.id == f.acceptedReview.id } })
        var proposals: [Conversation] = []
        var queued: [Task<Void, any Error>] = []
        defer { for task in queued { task.cancel() } }
        for index in 1...3 {
            var value = f.original
            value.messages[ri].text = "MULTI_QUEUE_VALUE_\(index)"
            value.messages[ri].deliveryStatus = .succeeded
            value.messages[ri].toolActivities[0].status = .succeeded
            value.messages[ri].toolActivities[0].result = "Saved queue item \(index)"
            value.messages[ci].transcriptCards = [f.acceptedReview]
            value.updatedAt = Date(timeIntervalSince1970: Double(1_100 + index))
            let proposed = value
            proposals.append(proposed)
            queued.append(Task {
                await probe.start(index)
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.execute(index)
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)),
                        historyComplete: true, expectedBinding: f.binding, bindingLease: binding, commit: { try lease.commit($0) })
                }
            })
            try await waitUntil { await probe.started.contains(index) }
            try await Task.sleep(for: .milliseconds(100))
        }
        queued[cancelledIndex - 1].cancel()
        await #expect(throws: CancellationError.self) { try await queued[cancelledIndex - 1].value }
        let waitingOperations = await probe.operations
        expectNoDifference(waitingOperations, [0])
        await gate.open()
        if firstFails { await #expect(throws: InjectedQuotaWriteFailure.operation) { try await first.value } }
        else { try await first.value }
        let survivors = (1...3).filter { $0 != cancelledIndex }
        for index in survivors { try await queued[index - 1].value }
        let operations = await probe.operations
        expectNoDifference(operations, [0] + survivors)
        let expected = proposals[try #require(survivors.last) - 1]
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), peer = try await reopened.conversation(id: f.peer.id)
        let replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(saved, expected); expectNoDifference(peer, f.peer)
        expectNoDifference(replica.snapshot.messages, expected.messages)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root), record = await disk.record(scope: "conversation", key: f.key)
        let generation: UInt64 = firstFails ? 2 : 3
        expectNoDifference(record?.generation, generation)
        expectNoDifference(record?.byteCount, Int64(try JSONEncoder().encode(expected).count))
        let usage = await disk.usage(); expectNoDifference(usage.reservationCount, 0)
        try await freshBoundSave(f, preserving: expected, account: account)
        let freshRecord = await f.ledger.record(scope: "conversation", key: f.key)
        expectNoDifference(freshRecord?.generation, generation + 1)
    }

    @Test(arguments: ["before-save", "after-save", "after-commit", "after-release"], [false, true])
    func queuedSavePreservesDurableReceiptsAfterReportedFailure(stage: String, historyComplete: Bool) async throws {
        let fault = SingleQuotaWriteFault()
        let f = try await boundFixture(quotaFaultInjector: { try fault.inject($0) })
        let predecessorGate = QuotaWriteGate(), failedGate = QuotaWriteGate(), nextGate = QuotaWriteGate()
        let probe = QueuedQuotaWriteProbe()
        defer {
            Task { await predecessorGate.open(); await failedGate.open(); await nextGate.open() }
            try? FileManager.default.removeItem(at: f.root)
        }
        let first = holdOriginalWrite(f, gate: predecessorGate)
        defer { first.cancel() }
        try await waitUntil { await predecessorGate.entered }
        let account = AgentWorkflowExecutionScope(), lease = try account.capture()
        let binding = try await f.store.leaseUniqueBinding(accountID: f.binding.accountID, agentID: f.binding.agentID,
            conversationID: f.original.id)
        defer { binding.close() }
        let date = Date(timeIntervalSince1970: 1_100)
        let failedRows: [ChatMessage] = [
            .init(role: .assistant, text: "DURABLE_BEFORE_REPORTED_FAILURE", createdAt: date),
            .init(role: .assistant, text: "", createdAt: date.addingTimeInterval(1), transcriptCards: [
                .init(lifecycle: .approved, createdAt: date, updatedAt: date,
                    payload: .autoReview(.init(reviewID: "boundary-completed-review", title: "Completed boundary decision")))
            ])
        ]
        var fullFailed = f.original
        fullFailed.messages += failedRows; fullFailed.updatedAt = date.addingTimeInterval(1)
        let failedCanonical = fullFailed
        var partialFailed = failedCanonical
        if !historyComplete { partialFailed.messages = failedRows }
        let failedRequest = partialFailed
        let failed = Task {
            await probe.start(1)
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(failedCanonical)) {
                await probe.execute(1); await failedGate.wait()
                if ["before-save", "after-release"].contains(stage) { throw InjectedQuotaWriteFailure.operation }
                try await f.store.upsert(failedRequest, replacingLoadedMessageIDs: Set(failedRequest.messages.map(\.id)),
                    historyComplete: historyComplete, expectedBinding: f.binding, bindingLease: binding, commit: { try lease.commit($0) })
                if stage == "after-save" { throw InjectedQuotaWriteFailure.operation }
            }
        }
        defer { failed.cancel() }
        try await waitUntil { await probe.started.contains(1) }
        await predecessorGate.open(); try await first.value
        try await waitUntil { await failedGate.entered }
        let sqlSaved = ["after-save", "after-commit"].contains(stage)
        let beforeNext = sqlSaved ? failedCanonical : f.original
        let nextRows: [ChatMessage] = [
            .init(role: .user, text: "New accepted input after reported failure", createdAt: Date(timeIntervalSince1970: 1_150)),
            .init(role: .assistant, text: "NEXT_QUEUED_SAVE", createdAt: Date(timeIntervalSince1970: 1_151))
        ]
        var fullNext = beforeNext
        fullNext.messages += nextRows; fullNext.updatedAt = Date(timeIntervalSince1970: 1_151)
        let expected = fullNext
        var partialNext = expected
        if !historyComplete { partialNext.messages = nextRows }
        let nextRequest = partialNext
        let next = Task {
            await probe.start(2)
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(expected)) {
                await probe.execute(2); await nextGate.wait()
                try await f.store.upsert(nextRequest, replacingLoadedMessageIDs: Set(nextRequest.messages.map(\.id)),
                    historyComplete: historyComplete, expectedBinding: f.binding, bindingLease: binding, commit: { try lease.commit($0) })
            }
        }
        defer { next.cancel() }
        try await waitUntil { await probe.started.contains(2) }
        try await Task.sleep(for: .milliseconds(100))
        let waitingOperations = await probe.operations
        expectNoDifference(waitingOperations, [1])
        if stage == "after-commit" { fault.arm(.afterCommitPersist) }
        if stage == "after-release" { fault.arm(.afterReleasePersist) }
        await failedGate.open()
        let reported: InjectedQuotaWriteFailure = stage == "after-commit" ? .persisted : .operation
        await #expect(throws: reported) { try await failed.value }
        try await waitUntil { await nextGate.entered }
        let actualBeforeNext = try await f.store.conversation(id: f.original.id)
        let replicaBeforeNext = try await f.store.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(actualBeforeNext, beforeNext)
        expectNoDifference(replicaBeforeNext.snapshot.messages, beforeNext.messages)
        expectNoDifference(fault.count, ["after-commit", "after-release"].contains(stage) ? 1 : 0)
        if stage == "after-commit" { expectNoDifference(fault.point, .afterCommitPersist) }
        if stage == "after-release" { expectNoDifference(fault.point, .afterReleasePersist) }
        let diskDuring = try StorageQuotaLedger.live(dataRoot: f.root)
        let recordDuring = await diskDuring.record(scope: "conversation", key: f.key), usageDuring = await diskDuring.usage()
        expectNoDifference(recordDuring?.generation, stage == "after-commit" ? 2 : 1)
        let charged = stage == "after-commit" ? failedCanonical : f.original
        expectNoDifference(recordDuring?.byteCount, Int64(try JSONEncoder().encode(charged).count))
        expectNoDifference(usageDuring.reservationCount, 1)
        await nextGate.open(); try await next.value
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let saved = try await reopened.conversation(id: f.original.id), peer = try await reopened.conversation(id: f.peer.id)
        let replica = try await reopened.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(saved, expected); expectNoDifference(peer, f.peer)
        expectNoDifference(replica.snapshot.messages, expected.messages)
        let operations = await probe.operations; expectNoDifference(operations, [1, 2])
        let diskAfter = try StorageQuotaLedger.live(dataRoot: f.root)
        let recordAfter = await diskAfter.record(scope: "conversation", key: f.key), usageAfter = await diskAfter.usage()
        let generation: UInt64 = stage == "after-commit" ? 3 : 2
        expectNoDifference(recordAfter?.generation, generation)
        expectNoDifference(recordAfter?.byteCount, Int64(try JSONEncoder().encode(expected).count))
        expectNoDifference(usageAfter.reservationCount, 0)
        try await freshBoundSave(f, preserving: expected, account: account)
        let freshRecord = await f.ledger.record(scope: "conversation", key: f.key)
        expectNoDifference(freshRecord?.generation, generation + 1)
    }
}

extension AppQuotaWriterTests {
    @Test(arguments: [false, true])
    func restoredRetirementSeedsMissingQuotaUntilStorageDeletionSucceeds(quotaReportsLateError: Bool) async throws {
        let fault = SingleQuotaWriteFault(), f = try await boundFixture(quotaFaultInjector: { try fault.inject($0) }), gate = QuotaWriteGate()
        defer { try? FileManager.default.removeItem(at: f.root) }
        await f.writer.restoreRetirements(conversationIDs: [f.original.id])
        _ = try await f.writer.reconcile { try await conversationInventory(f.store) }
        let target = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        #expect(target.generation == 1)
        let oldScan = Task {
            try await f.writer.reconcile {
                let records = try await conversationInventory(f.store)
                await gate.wait()
                return records
            }
        }
        defer { oldScan.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        if quotaReportsLateError { fault.arm(.afterRemovePersist) }
        if quotaReportsLateError {
            await #expect(throws: InjectedQuotaWriteFailure.persisted) {
                try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) }
            }
        } else { try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) } }
        await gate.open(); _ = try await oldScan.value
        #expect(await f.ledger.record(scope: "conversation", key: f.key) == nil)
        let finalPeer = await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString), savedPeer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(finalPeer, peerCharge); expectNoDifference(savedPeer, f.peer)
        #expect(await f.ledger.usage().reservationCount == 0)
        await #expect(throws: CancellationError.self) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                Issue.record("A restored retired UUID must stay fenced")
            }
        }
    }

    private func conversationInventory(_ store: ConversationStore) async throws -> [StorageQuotaRecord] {
        let conversations = try await store.load(), encoder = JSONEncoder()
        return try conversations.map { conversation in
            .init(scope: "conversation", key: conversation.id.uuidString,
                byteCount: Int64(try encoder.encode(conversation).count), generation: 1)
        }
    }

    @Test(arguments: ["save", "delete", "fail-before-delete", "fail-after-delete"])
    func inventoryScanKeepsChangesThatFinishBeforeItReturns(mutation: String) async throws {
        let f = try await boundFixture(), scanGate = QuotaWriteGate()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let originalCharge = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        let scan = Task {
            try await f.writer.reconcile {
                let records = try await conversationInventory(f.store)
                await scanGate.wait()
                return records
            }
        }
        defer { scan.cancel(); Task { await scanGate.open() } }
        try await waitUntil { await scanGate.entered }
        let complete = completedProposal(f, historyComplete: true)
        if mutation == "save" {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(complete)) {
                try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
            }
        } else if mutation == "delete" {
            try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) }
        } else {
            await #expect(throws: InjectedQuotaWriteFailure.operation) {
                try await f.writer.retire(scope: "conversation", key: f.key) {
                    if mutation == "fail-after-delete" { try await f.store.delete(id: f.original.id) }
                    throw InjectedQuotaWriteFailure.operation
                }
            }
        }
        let completedCharge = await f.ledger.record(scope: "conversation", key: f.key)
        await scanGate.open(); _ = try await scan.value
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let targetCharge = await disk.record(scope: "conversation", key: f.key), diskPeer = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(targetCharge, completedCharge); expectNoDifference(diskPeer, peerCharge)
        let usage = await disk.usage(), liveUsage = await f.ledger.usage()
        expectNoDifference(usage, liveUsage)
        #expect(usage.reservationCount == 0)
        let saved = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(peer, f.peer)
        if mutation == "save" {
            expectNoDifference(saved, complete)
            let byteCount = Int64(try JSONEncoder().encode(complete).count)
            #expect(targetCharge?.generation == 2 && targetCharge?.byteCount == byteCount)
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(complete)) {
                try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(complete.messages.map(\.id)), historyComplete: true)
            }
            #expect(await f.ledger.record(scope: "conversation", key: f.key)?.generation == 3)
        } else {
            expectNoDifference(saved, mutation == "fail-before-delete" ? f.original : nil)
            expectNoDifference(targetCharge, mutation == "delete" ? nil : originalCharge)
            try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) }
            _ = try await f.writer.reconcile { try await conversationInventory(f.store) }
            #expect(await f.ledger.record(scope: "conversation", key: f.key) == nil)
        }
        let replica = try await f.store.subscribeTranscript(conversationID: f.peer.id)
        expectNoDifference(replica.snapshot.messages, f.peer.messages)
    }

    @Test(arguments: [false, true])
    func scanStartedDuringActiveWriteKeepsItsFinishedRecord(firstFails: Bool) async throws {
        let f = try await boundFixture(), writeGate = QuotaWriteGate(), scanGate = QuotaWriteGate()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        let complete = completedProposal(f, historyComplete: true)
        let first = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(complete)) {
                try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
                await writeGate.wait()
                if firstFails { throw InjectedQuotaWriteFailure.operation }
            }
        }
        defer { first.cancel(); Task { await writeGate.open() } }
        try await waitUntil { await writeGate.entered }
        let scan = Task {
            try await f.writer.reconcile {
                let records = try await conversationInventory(f.store)
                await scanGate.wait()
                return records
            }
        }
        defer { scan.cancel(); Task { await scanGate.open() } }
        try await waitUntil { await scanGate.entered }
        await writeGate.open()
        if firstFails { await #expect(throws: InjectedQuotaWriteFailure.operation) { try await first.value } }
        else { try await first.value }
        let finishedCharge = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        await scanGate.open(); _ = try await scan.value
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let finalCharge = await disk.record(scope: "conversation", key: f.key), finalPeer = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(finalCharge, finishedCharge); expectNoDifference(finalPeer, peerCharge)
        #expect(finalCharge?.generation == (firstFails ? 1 : 2))
        #expect(await disk.usage().reservationCount == 0)
        let saved = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(saved, complete); expectNoDifference(peer, f.peer)
        _ = try await f.writer.reconcile { try await conversationInventory(f.store) }
        let refreshed = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let byteCount = Int64(try JSONEncoder().encode(complete).count)
        #expect(refreshed.generation == 1 && refreshed.byteCount == byteCount)
        try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(complete)) {
            try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(complete.messages.map(\.id)), historyComplete: true)
        }
        #expect(await f.ledger.record(scope: "conversation", key: f.key)?.generation == 2)
    }

    @Test(arguments: [false, true])
    func retiredInventoryCannotRestoreChargeAfterSuccessfulRetry(failureBeforeRetry: Bool) async throws {
        let f = try await boundFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let targetCharge = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        let capturedInventory = [targetCharge, peerCharge]
        if failureBeforeRetry {
            await #expect(throws: InjectedQuotaWriteFailure.operation) {
                try await f.writer.retire(scope: "conversation", key: f.key) { throw InjectedQuotaWriteFailure.operation }
            }
            _ = try await f.writer.reconcile(capturedInventory)
            let retained = await f.ledger.record(scope: "conversation", key: f.key)
            expectNoDifference(retained, targetCharge)
            let stored = try await f.store.conversation(id: f.original.id)
            expectNoDifference(stored, f.original)
        }
        try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) }
        _ = try await f.writer.reconcile(capturedInventory)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let record = await disk.record(scope: "conversation", key: f.key), peer = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        let usage = await disk.usage(), liveUsage = await f.ledger.usage()
        expectNoDifference(record, nil)
        expectNoDifference(peer, peerCharge)
        expectNoDifference(usage, liveUsage)
        #expect(usage.recordCount == 1 && usage.reservationCount == 0)
        #expect(usage.committedBytes == peerCharge.byteCount && usage.projectedBytes == peerCharge.byteCount)
        #expect(try await f.store.conversation(id: f.original.id) == nil)
        let storedPeer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(storedPeer, f.peer)
        await #expect(throws: CancellationError.self) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                Issue.record("Inventory must not reopen a retired UUID")
            }
        }
    }

    @Test(arguments: [false, true])
    func inventoryDuringFirstSaveDoesNotDiscardOwnedReservation(includesActiveRecord: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let complete = completedProposal(f, historyComplete: true), bytes = try JSONEncoder().encode(complete)
        let first = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: bytes) {
                try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(f.original.messages.map(\.id)), historyComplete: true)
                await gate.wait()
            }
        }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let peerCharge = StorageQuotaRecord(scope: "conversation", key: f.peer.id.uuidString,
            byteCount: Int64(try JSONEncoder().encode(f.peer).count), generation: 1)
        let targetInventory = StorageQuotaRecord(scope: "conversation", key: f.key, byteCount: Int64(bytes.count), generation: 1)
        _ = try await f.writer.reconcile([peerCharge] + (includesActiveRecord ? [targetInventory] : []))
        let pending = await f.ledger.usage()
        #expect(pending.reservationCount == 1, "An inventory row must not consume a live writer's reservation")
        #expect(pending.projectedBytes == peerCharge.byteCount + Int64(bytes.count))
        await gate.open()
        do { try await first.value }
        catch { Issue.record("The native first save must still commit after inventory: \(error)") }
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let record = await disk.record(scope: "conversation", key: f.key), usage = await disk.usage()
        #expect(record?.generation == 1 && record?.byteCount == Int64(bytes.count))
        #expect(usage.recordCount == 2 && usage.reservationCount == 0)
        let saved = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(saved, complete); expectNoDifference(peer, f.peer)
        let replica = try await f.store.subscribeTranscript(conversationID: f.original.id)
        expectNoDifference(replica.snapshot.messages, complete.messages)
        try await f.writer.perform(scope: "conversation", key: f.key, data: bytes) {
            try await f.store.upsert(complete, replacingLoadedMessageIDs: Set(complete.messages.map(\.id)), historyComplete: true)
        }
        #expect(await f.ledger.record(scope: "conversation", key: f.key)?.generation == 2)
    }

    @Test(arguments: [false, true])
    func retirementWaitsForActiveSaveAndRejectsCapturedQueue(firstFails: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.writer.perform(scope: "conversation", key: f.peer.id.uuidString, data: JSONEncoder().encode(f.peer)) {
            try await f.store.upsert(f.peer, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let peerRecord = await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString)
        let first = Task {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
                await gate.wait()
                if firstFails { throw InjectedQuotaWriteFailure.operation }
            }
        }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let proposed = completedProposal(f, historyComplete: true)
        let old = Task {
            await probe.start()
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                await probe.record("stale")
                try await f.store.upsert(proposed, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        defer { old.cancel() }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        let retirement = Task {
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("delete")
                try await f.store.delete(id: f.original.id)
            }
        }
        defer { retirement.cancel() }
        try await Task.sleep(for: .milliseconds(100))
        let lateProbe = QuotaWriteProbe()
        let late = Task {
            do {
                try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(proposed)) {
                    await probe.record("late")
                    try await f.store.upsert(proposed, replacingLoadedMessageIDs: [], historyComplete: true)
                }
                await lateProbe.finish()
            } catch { await lateProbe.finish(); throw error }
        }
        defer { late.cancel() }
        try await waitUntil { await lateProbe.finished }
        await #expect(throws: CancellationError.self) { try await late.value }
        let before = await probe.operations; expectNoDifference(before, [])
        #expect(try await f.store.conversation(id: f.original.id) != nil)
        await gate.open()
        if firstFails { await #expect(throws: InjectedQuotaWriteFailure.operation) { try await first.value } }
        else { try await first.value }
        await #expect(throws: CancellationError.self) { try await old.value }
        try await retirement.value
        let operations = await probe.operations; expectNoDifference(operations, ["delete"])
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let gone = try await reopened.conversation(id: f.original.id), peer = try await reopened.conversation(id: f.peer.id)
        expectNoDifference(gone, nil); expectNoDifference(peer, f.peer)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let removed = await disk.record(scope: "conversation", key: f.key), preserved = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        let usage = await disk.usage()
        expectNoDifference(removed, nil); expectNoDifference(preserved, peerRecord)
        expectNoDifference(usage.recordCount, 1); expectNoDifference(usage.reservationCount, 0)
        let date = Date(timeIntervalSince1970: 1_000)
        let fresh = Conversation(title: "Fresh conversation", messages: [.init(role: .user, text: "New accepted input", createdAt: date)], updatedAt: date)
        try await f.writer.perform(scope: "conversation", key: fresh.id.uuidString, data: JSONEncoder().encode(fresh)) {
            try await f.store.upsert(fresh, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let freshSaved = try await reopened.conversation(id: fresh.id)
        expectNoDifference(freshSaved, fresh)
    }

    @Test(arguments: [false, true])
    func failedRetirementRetainsChargeUntilSuccessfulRetry(afterSQL: Bool) async throws {
        let f = try await boundFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
            try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let charged = await f.ledger.record(scope: "conversation", key: f.key)
        await #expect(throws: InjectedQuotaWriteFailure.operation) {
            try await f.writer.retire(scope: "conversation", key: f.key) {
                if afterSQL { try await f.store.delete(id: f.original.id) }
                throw InjectedQuotaWriteFailure.operation
            }
        }
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let retained = await disk.record(scope: "conversation", key: f.key), usage = await disk.usage()
        expectNoDifference(retained, charged); expectNoDifference(usage.reservationCount, 0)
        let saved = try await f.store.conversation(id: f.original.id), peer = try await f.store.conversation(id: f.peer.id)
        expectNoDifference(saved, afterSQL ? nil : f.original); expectNoDifference(peer, f.peer)
        await #expect(throws: CancellationError.self) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                Issue.record("A retired UUID must reject even a newly submitted save")
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        try await f.writer.retire(scope: "conversation", key: f.key) { try await f.store.delete(id: f.original.id) }
        let final = try StorageQuotaLedger.live(dataRoot: f.root)
        let record = await final.record(scope: "conversation", key: f.key), finalUsage = await final.usage()
        expectNoDifference(record, nil); expectNoDifference(finalUsage.reservationCount, 0)
        #expect(try await f.store.conversation(id: f.original.id) == nil)
    }

    @Test(arguments: [StorageQuotaFaultPoint.afterTemporaryWriteBeforeRename, .afterRemovePersist])
    func retirementQuotaFailureMatchesDiskAndRetryFinishesDeletion(point: StorageQuotaFaultPoint) async throws {
        let fault = SingleQuotaWriteFault(), probe = QuotaWriteProbe()
        let f = try await boundFixture(quotaFaultInjector: { try fault.inject($0) })
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let charged = try #require(await f.ledger.record(scope: "conversation", key: f.key))
        let peerCharge = try #require(await f.ledger.record(scope: "conversation", key: f.peer.id.uuidString))
        let before = await f.ledger.usage(), ledgerURL = f.root.appending(path: "quota/storage-quota-v1.json")
        let durableBefore = try Data(contentsOf: ledgerURL)
        fault.arm(point)
        await #expect(throws: InjectedQuotaWriteFailure.persisted) {
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("delete")
                try await f.store.delete(id: f.original.id)
            }
        }
        expectNoDifference(fault.count, 1); expectNoDifference(fault.point, point)
        let reopenedStore = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let gone = try await reopenedStore.conversation(id: f.original.id), peer = try await reopenedStore.conversation(id: f.peer.id)
        expectNoDifference(gone, nil); expectNoDifference(peer, f.peer)
        let replica = try await reopenedStore.subscribeTranscript(conversationID: f.peer.id)
        expectNoDifference(replica.snapshot.messages, f.peer.messages)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let memoryUsage = await f.ledger.usage(), diskUsage = await disk.usage()
        let memoryRecord = await f.ledger.record(scope: "conversation", key: f.key)
        let diskRecord = await disk.record(scope: "conversation", key: f.key)
        let diskPeer = await disk.record(scope: "conversation", key: f.peer.id.uuidString)
        let removalPersisted = point == .afterRemovePersist
        expectNoDifference(memoryRecord, removalPersisted ? nil : charged)
        expectNoDifference(diskRecord, memoryRecord); expectNoDifference(diskPeer, peerCharge)
        expectNoDifference(memoryUsage, diskUsage)
        expectNoDifference(diskUsage.committedBytes, before.committedBytes - (removalPersisted ? charged.byteCount : 0))
        expectNoDifference(diskUsage.projectedBytes, diskUsage.committedBytes)
        expectNoDifference(diskUsage.recordCount, removalPersisted ? 1 : 2)
        expectNoDifference(diskUsage.reservationCount, 0)
        expectNoDifference(diskUsage.ledgerGeneration, before.ledgerGeneration + (removalPersisted ? 1 : 0))
        #expect((try Data(contentsOf: ledgerURL) == durableBefore) == !removalPersisted)
        await #expect(throws: CancellationError.self) {
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                Issue.record("A quota removal error must not reopen the retired UUID")
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        try await f.writer.retire(scope: "conversation", key: f.key) {
            await probe.record("retry")
            try await f.store.delete(id: f.original.id)
        }
        let operations = await probe.operations; expectNoDifference(operations, ["delete", "retry"])
        let final = try StorageQuotaLedger.live(dataRoot: f.root)
        let finalUsage = await final.usage(), finalMemoryUsage = await f.ledger.usage()
        let finalRecord = await final.record(scope: "conversation", key: f.key)
        let finalPeer = await final.record(scope: "conversation", key: f.peer.id.uuidString)
        expectNoDifference(finalRecord, nil); expectNoDifference(finalPeer, peerCharge)
        expectNoDifference(finalUsage, finalMemoryUsage)
        expectNoDifference(finalUsage.recordCount, 1); expectNoDifference(finalUsage.reservationCount, 0)
        expectNoDifference(finalUsage.committedBytes, peerCharge.byteCount)
        expectNoDifference(finalUsage.ledgerGeneration, before.ledgerGeneration + 1)
        expectNoDifference(fault.count, 1)
        let date = Date(timeIntervalSince1970: 1_000)
        let fresh = Conversation(title: "Fresh after deletion retry", messages: [
            .init(role: .user, text: "New accepted input", createdAt: date)
        ], updatedAt: date)
        try await f.writer.perform(scope: "conversation", key: fresh.id.uuidString, data: JSONEncoder().encode(fresh)) {
            try await f.store.upsert(fresh, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let freshSaved = try await reopenedStore.conversation(id: fresh.id), preservedPeer = try await reopenedStore.conversation(id: f.peer.id)
        expectNoDifference(freshSaved, fresh); expectNoDifference(preservedPeer, f.peer)
        let freshDisk = try StorageQuotaLedger.live(dataRoot: f.root)
        let freshCharge = await freshDisk.record(scope: "conversation", key: fresh.id.uuidString)
        let stillGone = await freshDisk.record(scope: "conversation", key: f.key), freshUsage = await freshDisk.usage()
        expectNoDifference(freshCharge?.generation, 1)
        expectNoDifference(freshCharge?.byteCount, Int64(try JSONEncoder().encode(fresh).count))
        expectNoDifference(stillGone, nil)
        expectNoDifference(freshUsage.recordCount, 2); expectNoDifference(freshUsage.reservationCount, 0)
        expectNoDifference(freshUsage.committedBytes, peerCharge.byteCount + Int64(try JSONEncoder().encode(fresh).count))
    }

    @Test(arguments: [false, true])
    func repeatedRetirementsKeepTheirPermitAndLeaveOtherRecordsWritable(cancelSecond: Bool) async throws {
        let f = try await boundFixture(), gate = QuotaWriteGate(), probe = QuotaWriteProbe()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for conversation in [f.original, f.peer] {
            try await f.writer.perform(scope: "conversation", key: conversation.id.uuidString, data: JSONEncoder().encode(conversation)) {
                try await f.store.upsert(conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        let originalRecord = await f.ledger.record(scope: "conversation", key: f.key)
        let first = Task {
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("first")
                try await f.store.delete(id: f.original.id)
                await gate.wait()
            }
        }
        defer { first.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        let second = Task {
            await probe.start()
            try await f.writer.retire(scope: "conversation", key: f.key) {
                await probe.record("second")
                try await f.store.delete(id: f.original.id)
            }
        }
        defer { second.cancel() }
        try await waitUntil { await probe.started }
        try await Task.sleep(for: .milliseconds(100))
        if cancelSecond {
            second.cancel()
            await #expect(throws: CancellationError.self) { try await second.value }
        }
        var nextPeer = f.peer; nextPeer.title = "New unrelated title"
        let peer = nextPeer
        try await f.writer.perform(scope: "conversation", key: peer.id.uuidString, data: JSONEncoder().encode(peer)) {
            try await f.store.upsert(peer, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        let held = await f.ledger.record(scope: "conversation", key: f.key)
        expectNoDifference(held, originalRecord)
        let before = await probe.operations; expectNoDifference(before, ["first"])
        await gate.open(); try await first.value
        if !cancelSecond { try await second.value }
        let after = await probe.operations; expectNoDifference(after, cancelSecond ? ["first"] : ["first", "second"])
        let cancelledCleanup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await f.writer.perform(scope: "conversation", key: f.key, data: JSONEncoder().encode(f.original)) {
                Issue.record("Cancelled cleanup cannot recreate a retired conversation charge")
                try await f.store.upsert(f.original, replacingLoadedMessageIDs: [], historyComplete: true)
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelledCleanup.value }
        let reopened = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let gone = try await reopened.conversation(id: f.original.id), savedPeer = try await reopened.conversation(id: peer.id)
        expectNoDifference(gone, nil); expectNoDifference(savedPeer, peer)
        let replica = try await reopened.subscribeTranscript(conversationID: peer.id)
        expectNoDifference(replica.snapshot.messages, f.peer.messages)
        let disk = try StorageQuotaLedger.live(dataRoot: f.root)
        let removed = await disk.record(scope: "conversation", key: f.key), peerRecord = await disk.record(scope: "conversation", key: peer.id.uuidString)
        let usage = await disk.usage()
        expectNoDifference(removed, nil); expectNoDifference(peerRecord?.generation, 2)
        expectNoDifference(peerRecord?.byteCount, Int64(try JSONEncoder().encode(peer).count))
        expectNoDifference(usage.recordCount, 1); expectNoDifference(usage.reservationCount, 0)
    }
}
