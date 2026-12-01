import Darwin
import Foundation
import Testing
@testable import FiliconAgents

@Suite("Workflow library cross-process coordination", .timeLimit(.minutes(1)))
struct AgentWorkflowCoordinationTests {
    private func root() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "filicon-workflow-coordination-\(UUID())")
    }
    private func workflow(_ id: String) -> AgentWorkflow {
        .init(id: id, name: id, steps: [.prompt("Review")])
    }

    @Test func staleInstanceCannotEraseAnotherInstanceAndCanRetry() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        let first = try AgentWorkflowStore(persistenceURL: file), second = try AgentWorkflowStore(persistenceURL: file)
        _ = try await first.create(workflow("first"))
        await #expect(throws: (any Error).self) { _ = try await second.create(workflow("second")) }
        let afterConflict = try AgentWorkflowStore(persistenceURL: file)
        #expect(await afterConflict.list().map(\.id) == ["first"])
        _ = try await second.create(workflow("second"))
        let reopened = try AgentWorkflowStore(persistenceURL: file)
        #expect(await reopened.list().map(\.id) == ["first", "second"])
    }

    @Test func restoredBytesCannotReviveAnOldSnapshot() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        let first = try AgentWorkflowStore(persistenceURL: file)
        _ = try await first.create(workflow("original"))
        let stale = try AgentWorkflowStore(persistenceURL: file)
        let original = try Data(contentsOf: file)
        _ = try await first.create(workflow("temporary"))
        try await first.replace(with: original)
        await #expect(throws: (any Error).self) { _ = try await stale.create(workflow("stale")) }
        let reopened = try AgentWorkflowStore(persistenceURL: file)
        #expect(await reopened.list().map(\.id) == ["original"])
    }

    @Test func simultaneousInstancesCannotBothCommitAnEmptySnapshot() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        let first = try AgentWorkflowStore(persistenceURL: file), second = try AgentWorkflowStore(persistenceURL: file)
        func attempt(_ store: AgentWorkflowStore, id: String) async -> Bool {
            do { _ = try await store.create(workflow(id)); return true } catch { return false }
        }
        async let a = attempt(first, id: "first")
        async let b = attempt(second, id: "second")
        let results = await [a, b]
        #expect(results.filter { $0 }.count == 1)
        let reopened = try AgentWorkflowStore(persistenceURL: file)
        #expect(await reopened.list().count == 1)
    }

    @Test(arguments: ["write", "delete"])
    func externalEditInvalidatesApprovedSnapshot(action: String) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json"), owner = UUID()
        let first = try AgentWorkflowStore(persistenceURL: file)
        let existing = try await first.create(.init(id: "original", agentID: owner, name: "Original", steps: [.prompt("Keep")]))
        let snapshot = await first.writeSnapshot()
        let other = try AgentWorkflowStore(persistenceURL: file)
        _ = try await other.create(workflow("external"))
        if action == "write" {
            let proposed = AgentWorkflow(id: "proposed", agentID: owner, name: "Proposed", description: "Review", steps: [.prompt("Check")])
            let change = AgentWorkflowWrite(requesterID: owner, expectedRevision: snapshot.revision, previous: nil, proposed: proposed)
            let lifetime = AgentWorkflowWriteLifetime()
            await #expect(throws: AgentWorkflowWriteError.stale) { _ = try await first.applyAgentWrite(change, lifetime: lifetime) }
            #expect(lifetime.committed(for: change) == nil)
        } else {
            let change = AgentWorkflowDeletion(requesterID: owner, expectedRevision: snapshot.revision, workflow: existing)
            let lifetime = AgentWorkflowDeletionLifetime()
            await #expect(throws: AgentWorkflowWriteError.stale) { try await first.applyAgentDeletion(change, lifetime: lifetime) }
            #expect(!lifetime.committed(change))
        }
        let reopened = try AgentWorkflowStore(persistenceURL: file)
        #expect(await reopened.list().map(\.id) == ["external", "original"])
        #expect(await first.list().map(\.id) == ["external", "original"])
    }

    @Test func readsRefreshAndInvalidatePriorApprovalRevision() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        let first = try AgentWorkflowStore(persistenceURL: file), other = try AgentWorkflowStore(persistenceURL: file)
        let before = await first.writeSnapshot()
        _ = try await other.create(workflow("external"))
        let after = await first.writeSnapshot()
        #expect(after.revision != before.revision)
        #expect(after.workflows.map(\.id) == ["external"])
    }

    @Test func legacyStoreGainsGenerationAndCorruptRevisionCannotBeOverwritten() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = try AgentWorkflowCodec.serialize(.init(workflows: [workflow("legacy")]))
        try legacy.write(to: file)
        let store = try AgentWorkflowStore(persistenceURL: file)
        _ = try await store.create(workflow("added"))
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let generation = try #require(raw["storeRevision"] as? String)
        #expect(UUID(uuidString: generation) != nil)
        raw["storeRevision"] = NSNull()
        let corrupted = try JSONSerialization.data(withJSONObject: raw)
        try corrupted.write(to: file, options: .atomic)
        #expect(throws: AgentWorkflowError.malformed("invalid store revision")) { _ = try AgentWorkflowStore(persistenceURL: file) }
        await #expect(throws: (any Error).self) { _ = try await store.create(workflow("unsafe")) }
        #expect(try Data(contentsOf: file) == corrupted)
    }

    @Test(arguments: ["symlink", "hardlink", "directory"])
    func unsafeLockFileIsRejected(kind: String) throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "workflows.json"), lock = root.appending(path: ".workflows.json.lock")
        let outside = root.appending(path: "outside")
        try Data("untouched".utf8).write(to: outside)
        switch kind {
        case "symlink": try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: outside)
        case "hardlink": try #require(Darwin.link(outside.path, lock.path) == 0)
        default: try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        }
        #expect(throws: (any Error).self) { _ = try AgentWorkflowStore(persistenceURL: file) }
        #expect(try Data(contentsOf: outside) == Data("untouched".utf8))
    }

    @Test func workflowWriterWaitsForIndependentProcessLock() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflows.json")
        let store = try AgentWorkflowStore(persistenceURL: file)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'a+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        sys.stdout.write('D'); sys.stdout.flush()
        """, root.appending(path: ".workflows.json.lock").path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        var completed = false
        defer { try? input.fileHandleForWriting.close(); if !completed && process.isRunning { process.terminate() } }
        func signal() throws -> Data? {
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            try #require(Darwin.poll(&descriptor, 1, 5_000) > 0, "Timed out waiting for the isolated process")
            return try output.fileHandleForReading.read(upToCount: 1)
        }
        #expect(try signal() == Data("R".utf8))
        let task = Task { try await store.create(workflow("held")) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        #expect(try signal() == Data("D".utf8)); completed = true
        _ = try await task.value
        #expect(await store.list().map(\.id) == ["held"])
    }
}
