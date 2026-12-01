import Foundation
import Darwin
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Workflow session binding process coordination", .timeLimit(.minutes(1)))
struct WorkflowSessionBindingProcessTests {
    @Test func competingStoresCannotOverwriteReviewedBindings() async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-binding-race-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflow-direct-sessions.json")
        let one = try WorkflowDirectSessionBindingStore(url: file), two = try WorkflowDirectSessionBindingStore(url: file)
        let profile = AgentProfile(name: "Synthetic")
        var conversation = Conversation(); conversation.agentBinding = .init(accountID: "local", agentID: profile.id)
        func makeBinding(_ id: String) throws -> WorkflowDirectSessionBinding {
            let workflow = try AgentWorkflow(id: id, agentID: profile.id, name: id, steps: [.prompt("run")]).validated()
            return try .init(workflow: workflow, references: [], accountID: "local", conversation: conversation, profile: profile)
        }
        let first = try makeBinding("one"), second = try makeBinding("two")
        let firstLease = try AgentWorkflowExecutionScope().capture(), secondLease = try AgentWorkflowExecutionScope().capture()
        async let firstSave: Void = one.save(first, replacing: nil, lease: firstLease)
        async let secondSave: Void = two.save(second, replacing: nil, lease: secondLease)
        _ = try await (firstSave, secondSave)
        let saved = try await one.list()
        #expect(Set(saved.map(\.id)) == Set([first.id, second.id]))
        let replacementA = try makeBinding("one"), replacementB = try makeBinding("one")
        let leaseA = try AgentWorkflowExecutionScope().capture(), leaseB = try AgentWorkflowExecutionScope().capture()
        async let attemptA: Bool = { do { try await one.save(replacementA, replacing: first, lease: leaseA); return true } catch { return false } }()
        async let attemptB: Bool = { do { try await two.save(replacementB, replacing: first, lease: leaseB); return true } catch { return false } }()
        let (wonA, wonB) = await (attemptA, attemptB)
        #expect(wonA != wonB)
        let result = try #require(try await one.binding(workflowID: "one"))
        #expect(result == (wonA ? replacementA : replacementB))
        #expect(try await two.binding(workflowID: "two") == second)
    }

    @Test(arguments: ["symlink", "hardlink"])
    func unsafeLockFilesCannotBeUsed(kind: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-binding-unsafe-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflow-direct-sessions.json"), lock = root.appending(path: ".workflow-direct-sessions.json.lock")
        let store = try WorkflowDirectSessionBindingStore(url: file)
        try FileManager.default.removeItem(at: lock)
        let target = root.appending(path: "unrelated"); try Data("fixture".utf8).write(to: target)
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target) }
        else { try FileManager.default.linkItem(at: target, to: lock) }
        await #expect(throws: (any Error).self) { try await store.list() }
        #expect(try Data(contentsOf: target) == Data("fixture".utf8))
    }

    @Test func saveWaitsForAnotherProcessHoldingTheBindingLock() async throws {
        let root = TestScratch.directory.appending(path: "filicon-workflow-binding-lock-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "workflow-direct-sessions.json")
        let store = try WorkflowDirectSessionBindingStore(url: file)
        let profile = AgentProfile(name: "Synthetic")
        let workflow = try AgentWorkflow(id: "fixture", agentID: profile.id, name: "Fixture", steps: [.prompt("run")]).validated()
        var conversation = Conversation()
        conversation.agentBinding = .init(accountID: "local", agentID: profile.id)
        let binding = try WorkflowDirectSessionBinding(workflow: workflow, references: [], accountID: "local",
                                                        conversation: conversation, profile: profile)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, sys
        with open(sys.argv[1], 'w+') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            sys.stdout.write('R'); sys.stdout.flush()
            sys.stdin.buffer.read(1)
        """, root.appending(path: ".workflow-direct-sessions.json.lock").path]
        process.standardInput = input; process.standardOutput = output
        try process.run(); try? output.fileHandleForWriting.close()
        defer { try? input.fileHandleForWriting.close(); if process.isRunning { process.terminate() } }
        var poller = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
        try #require(Darwin.poll(&poller, 1, 5_000) > 0)
        #expect(try output.fileHandleForReading.read(upToCount: 1) == Data("R".utf8))
        let lease = try AgentWorkflowExecutionScope().capture()
        let save = Task { try await store.save(binding, replacing: nil, lease: lease) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try input.fileHandleForWriting.write(contentsOf: Data([1]))
        try await save.value
        #expect(try await store.binding(workflowID: workflow.id) == binding)
    }
}
