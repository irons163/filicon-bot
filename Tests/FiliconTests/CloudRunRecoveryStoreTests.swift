import Foundation
import CryptoKit
import Testing
@testable import FiliconPersistence

private enum CloudRecoveryInjectedFailure: Error { case injected }

@Suite("Durable cloud recovery store")
struct CloudRunRecoveryStoreTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "filicon-cloud-store-\(UUID())", directoryHint: .isDirectory)
    }

    @Test func migrationReceiptPreventsACompletedRunFromReturning() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root)
        let key = "scope.run.\(UUID())"
        #expect(try store.importPreferences([key: "remote-1"]) == [key])
        let lease = try #require(try store.claim(key: key, expectedRemoteID: "remote-1"))
        #expect(try store.value(for: key) == "remote-1")
        try store.finish(lease, clear: true)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.importPreferences([key: "remote-1"]) == [key])
        #expect(try reopened.value(for: key) == nil)
        #expect(throws: CloudRunRecoveryError.staleRecord) { try reopened.importPreferences([key: "replacement"]) }
        #expect(try reopened.value(for: key) == nil)
    }

    @Test func leasesFenceOtherInstancesAndDoNotOverwriteAReplacement() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try CloudRunRecoveryStore(rootURL: root), second = try CloudRunRecoveryStore(rootURL: root)
        let key = "scope.run.\(UUID())"
        let lease = try #require(try first.claim(key: key, expectedRemoteID: nil))
        try first.validate(lease, key: key, expectedRemoteID: nil)
        #expect(throws: CloudRunRecoveryError.staleRecord) { try first.validate(lease, key: "other", expectedRemoteID: nil) }
        #expect(throws: CloudRunRecoveryError.closedLease) { try second.validate(lease, key: key, expectedRemoteID: nil) }
        try first.record("remote-1", using: lease)
        #expect(try second.claim(key: key, expectedRemoteID: "remote-1") == nil)
        #expect(throws: CloudRunRecoveryError.staleRecord) { try first.record("replacement", using: lease) }
        #expect(try first.value(for: key) == "remote-1")
        try first.finish(lease, clear: false)
        #expect(throws: CloudRunRecoveryError.closedLease) { try first.record("remote-1", using: lease) }
        #expect(throws: CloudRunRecoveryError.closedLease) { try first.validate(lease, key: key, expectedRemoteID: "remote-1") }
        #expect(try second.claim(key: key, expectedRemoteID: "stale") == nil)
        let next = try #require(try second.claim(key: key, expectedRemoteID: "remote-1"))
        try second.finish(next, clear: true)
        #expect(try first.value(for: key) == nil)
    }

    @Test func reviewTransferIsAtomicAndCannotMoveAnOwnedRun() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try CloudRunRecoveryStore(rootURL: root), second = try CloudRunRecoveryStore(rootURL: root)
        let old = "old.\(UUID())", new = "new.\(UUID())"
        _ = try first.importPreferences([old: "remote-1"])
        let owner = try #require(try first.claim(key: old, expectedRemoteID: "remote-1"))
        #expect(try second.transfer(sourceKey: old, expectedRemoteID: "remote-1", destinationKey: new) == nil)
        #expect(throws: CloudRunRecoveryError.staleRecord) { try second.importPreferences([old: "replacement"]) }
        #expect(try second.value(for: old) == "remote-1")
        try first.finish(owner, clear: false)
        #expect(try second.transfer(sourceKey: old, expectedRemoteID: "remote-1", destinationKey: new) == true)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.value(for: old) == nil)
        #expect(try reopened.value(for: new) == "remote-1")
        _ = try reopened.importPreferences([old: "remote-1"])
        #expect(try reopened.value(for: old) == nil)
    }

    @Test(arguments: ["import", "transfer"])
    func failedTransactionLeavesNoPartialMigrationOrTransfer(point: String) throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let healthy = try CloudRunRecoveryStore(rootURL: root)
        let old = "old.\(UUID())", new = "new.\(UUID())"
        if point == "transfer" { _ = try healthy.importPreferences([old: "remote-1"]) }
        let faulty = try CloudRunRecoveryStore(rootURL: root) { checkpoint in
            switch (point, checkpoint) {
            case ("import", .importAfterRecord), ("transfer", .transferAfterDestination): throw CloudRecoveryInjectedFailure.injected
            default: break
            }
        }
        if point == "import" {
            #expect(throws: CloudRecoveryInjectedFailure.self) { try faulty.importPreferences([old: "remote-1"]) }
            #expect(try healthy.value(for: old) == nil)
            #expect(try healthy.importPreferences([old: "remote-1"]) == [old])
        } else {
            #expect(throws: CloudRecoveryInjectedFailure.self) { try faulty.transfer(sourceKey: old, expectedRemoteID: "remote-1", destinationKey: new) }
            #expect(try healthy.value(for: old) == "remote-1")
            #expect(try healthy.value(for: new) == nil)
            #expect(try healthy.transfer(sourceKey: old, expectedRemoteID: "remote-1", destinationKey: new) == true)
        }
    }

    @Test func unconfirmedStartSurvivesReopenAndNeedsExplicitAcknowledgment() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "scope.\(UUID())", request = UUID()
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        try store.prepareStart(request, using: lease)
        #expect(try store.pendingStarts(prefix: "scope.")[key] == request)
        #expect(try store.canReviewPendingStart(key: key, requestID: request) == false)
        #expect(try store.acknowledgePendingStart(key: key, requestID: request) == nil)
        try store.finish(lease, clear: false)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.pendingStarts(prefix: "scope.")[key] == request)
        #expect(try reopened.claim(key: key, expectedRemoteID: nil) == nil)
        #expect(try reopened.acknowledgePendingStart(key: key, requestID: UUID()) == false)
        #expect(try reopened.canReviewPendingStart(key: key, requestID: request))
        #expect(try reopened.acknowledgePendingStart(key: key, requestID: request) == true)
        #expect(try reopened.pendingStarts(prefix: "scope.").isEmpty)
    }

    @Test func acknowledgedStartAtomicallyReplacesItsMarker() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "scope.\(UUID())", request = UUID()
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        try store.prepareStart(request, using: lease)
        #expect(throws: CloudRunRecoveryError.staleRecord) { try store.recordStarted("remote-1", requestID: UUID(), using: lease) }
        #expect(throws: CloudRunRecoveryError.staleRecord) { try store.record("remote-1", using: lease) }
        try store.recordStarted("remote-1", requestID: request, using: lease)
        #expect(try store.value(for: key) == "remote-1")
        #expect(try store.pendingStarts(prefix: "scope.").isEmpty)
        try store.finish(lease, clear: false)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        let next = try #require(try reopened.claim(key: key, expectedRemoteID: "remote-1"))
        try reopened.finish(next, clear: true)
    }

    @Test func concurrentStartsForTheSameAgentCreateOnlyOnePendingMarker() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try CloudRunRecoveryStore(rootURL: root), second = try CloudRunRecoveryStore(rootURL: root)
        let prefix = "FiliconCloudAgentRun.v3.\(String(repeating: "a", count: 64))."
        let agent = UUID(), otherAgent = UUID()
        func key(_ binding: String, _ id: UUID) -> String {
            "\(prefix)\(binding).\(id.uuidString.lowercased()).\(UUID().uuidString.lowercased())"
        }
        let one = key("anonymous", agent), two = key(String(repeating: "b", count: 64), agent)
        let firstLease = try #require(try first.claim(key: one, expectedRemoteID: nil))
        let secondLease = try #require(try second.claim(key: two, expectedRemoteID: nil))
        let firstTask = Task.detached { () -> Bool? in
            do { try first.prepareStart(UUID(), using: firstLease, scopePrefix: prefix, agentID: agent); return true }
            catch CloudRunRecoveryError.pendingStartExists { return false }
            catch { return nil }
        }
        let secondTask = Task.detached { () -> Bool? in
            do { try second.prepareStart(UUID(), using: secondLease, scopePrefix: prefix, agentID: agent); return true }
            catch CloudRunRecoveryError.pendingStartExists { return false }
            catch { return nil }
        }
        let firstResult = await firstTask.value, secondResult = await secondTask.value
        #expect(firstResult != nil && secondResult != nil && firstResult != secondResult)
        #expect(try first.pendingStarts(prefix: prefix).count == 1)
        let other = key("anonymous", otherAgent)
        let otherLease = try #require(try first.claim(key: other, expectedRemoteID: nil))
        try first.prepareStart(UUID(), using: otherLease, scopePrefix: prefix, agentID: otherAgent)
        #expect(try first.pendingStarts(prefix: prefix).count == 2)
        try first.finish(firstLease, clear: true)
        try second.finish(secondLease, clear: true)
        try first.finish(otherLease, clear: true)
    }

    @Test func failedStartAcknowledgmentRollsBackToThePendingMarker() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let faulty = try CloudRunRecoveryStore(rootURL: root) { checkpoint in
            if case .startAfterRecord = checkpoint { throw CloudRecoveryInjectedFailure.injected }
        }
        let key = "scope.\(UUID())", request = UUID()
        let lease = try #require(try faulty.claim(key: key, expectedRemoteID: nil))
        try faulty.prepareStart(request, using: lease)
        #expect(throws: CloudRecoveryInjectedFailure.self) { try faulty.recordStarted("remote-1", requestID: request, using: lease) }
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.value(for: key) == nil)
        #expect(try reopened.pendingStarts(prefix: "scope.")[key] == request)
        try faulty.finish(lease, clear: false)
        #expect(try reopened.acknowledgePendingStart(key: key, requestID: request) == true)
    }

    @Test func inconsistentPendingAndKnownRunFailsClosed() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "scope.\(UUID())", request = UUID()
        let lease = try #require(try store.claim(key: key, expectedRemoteID: nil))
        try store.prepareStart(request, using: lease)
        try store.finish(lease, clear: false)
        let database = try SQLiteDatabase(url: root.appending(path: ".cloud-run-recovery/runs.sqlite"))
        let query = try database.prepare("INSERT INTO cloud_runs(key,remote_id) VALUES(?,?)", operation: "inject inconsistent state")
        try query.bind(key, at: 1); try query.bind("remote-1", at: 2); _ = try query.step()
        #expect(throws: CloudRunRecoveryError.invalidRecord) { try store.pendingStarts(prefix: "scope.") }
        #expect(throws: CloudRunRecoveryError.invalidRecord) { try store.canReviewPendingStart(key: key, requestID: request) }
        #expect(throws: CloudRunRecoveryError.invalidRecord) { try store.acknowledgePendingStart(key: key, requestID: request) }
        #expect(try store.value(for: key) == "remote-1")
    }

    @Test(.timeLimit(.minutes(1))) func anotherProcessOwnsTheSlotUntilItExits() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "scope.\(UUID())"
        _ = try store.importPreferences([key: "remote-1"])
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let lock = root.appending(path: ".cloud-run-recovery/lease.\(hash)")
        let marker = root.appending(path: "lock-ready")
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "use Fcntl qw(:flock); open(my $l, '>>', $ARGV[0]) or die; flock($l, LOCK_EX) or die; open(my $m, '>', $ARGV[1]) or die; print $m 'ready'; close($m); <STDIN>;", lock.path, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        #expect(try store.claim(key: key, expectedRemoteID: "remote-1") == nil)
        process.terminate()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        let lease = try #require(try store.claim(key: key, expectedRemoteID: "remote-1"))
        try store.finish(lease, clear: true)
    }

    @Test(.timeLimit(.minutes(1))) func interruptedDatabaseTransactionCannotPartiallyTransferRun() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), old = "old.\(UUID())", new = "new.\(UUID())"
        _ = try store.importPreferences([old: "remote-1"])
        let database = root.appending(path: ".cloud-run-recovery/runs.sqlite"), marker = root.appending(path: "transaction-ready")
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import sqlite3,sys; c=sqlite3.connect(sys.argv[1], isolation_level=None); c.execute('BEGIN IMMEDIATE'); c.execute('DELETE FROM cloud_runs WHERE key=?',(sys.argv[2],)); c.execute('INSERT INTO cloud_runs(key,remote_id) VALUES(?,?)',(sys.argv[3],'remote-1')); open(sys.argv[4],'w').write('ready'); sys.stdin.read()", database.path, old, new, marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        process.terminate()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.value(for: old) == "remote-1")
        #expect(try reopened.value(for: new) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func pendingStartRemainsAfterItsOwningProcessDies() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "scope.\(UUID())", request = UUID()
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let lock = root.appending(path: ".cloud-run-recovery/lease.\(hash)")
        let database = root.appending(path: ".cloud-run-recovery/runs.sqlite"), marker = root.appending(path: "pending-ready")
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import fcntl,sqlite3,sys; f=open(sys.argv[1],'a+'); fcntl.flock(f,fcntl.LOCK_EX); c=sqlite3.connect(sys.argv[2]); c.execute('PRAGMA synchronous=FULL'); c.execute('INSERT INTO cloud_pending_starts(key,request_id) VALUES(?,?)',(sys.argv[3],sys.argv[4])); c.commit(); open(sys.argv[5],'w').write('ready'); sys.stdin.read()", lock.path, database.path, key, request.uuidString.lowercased(), marker.path]
        process.standardInput = input
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        #expect(try store.pendingStarts(prefix: "scope.")[key] == request)
        #expect(try store.acknowledgePendingStart(key: key, requestID: request) == nil)
        process.terminate()
        while process.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        let reopened = try CloudRunRecoveryStore(rootURL: root)
        #expect(try reopened.pendingStarts(prefix: "scope.")[key] == request)
        #expect(try reopened.value(for: key) == nil)
        #expect(try reopened.claim(key: key, expectedRemoteID: nil) == nil)
        #expect(try reopened.acknowledgePendingStart(key: key, requestID: request) == true)
    }

    @Test func symlinkDatabaseIsRejectedWithoutChangingItsTarget() throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: ".cloud-run-recovery", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = root.appending(path: "unrelated")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "runs.sqlite"), withDestinationURL: target)
        #expect(throws: CloudRunRecoveryError.unsafeStorage) { try CloudRunRecoveryStore(rootURL: root) }
        #expect(try Data(contentsOf: target) == Data("untouched".utf8))
    }

    @Test(arguments: ["symlink", "hardlink", "directory"])
    func unsafeLeasePathsAreRejectedWithoutChangingTheirTargets(kind: String) throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CloudRunRecoveryStore(rootURL: root), key = "unsafe.\(UUID())"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        let path = root.appending(path: ".cloud-run-recovery/lease.\(hash)")
        let target = root.appending(path: "unrelated")
        try Data("untouched".utf8).write(to: target)
        switch kind {
        case "symlink": try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
        case "hardlink": try FileManager.default.linkItem(at: target, to: path)
        default: try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        #expect(throws: CloudRunRecoveryError.unsafeStorage) { try store.claim(key: key, expectedRemoteID: nil) }
        #expect(try Data(contentsOf: target) == Data("untouched".utf8))
    }
}
