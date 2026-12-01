import Foundation
import Testing
@testable import FiliconAgents

private actor WorkflowFirstLockGate {
    private var first: CheckedContinuation<Void, Never>?
    func wait() async {
        if let first { self.first = nil; first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

@Suite("Workflow first lock acquisition")
struct WorkflowFirstLockTests {
    @Test func symbolicLinkLockIsRejectedWithoutTouchingItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-lock-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel"), file = root.appending(path: "workflows.json")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".workflows.json.lock"), withDestinationURL: target)
        #expect(throws: (any Error).self) { try AgentWorkflowSafePersistence.withStoreLock(file, fileManager: .default) {} }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test func concurrentFirstOpenDoesNotFail() async throws {
        for _ in 0..<32 {
            let root = FileManager.default.temporaryDirectory.appending(path: "workflow-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "workflows.json"), gate = WorkflowFirstLockGate()
            async let a: Void = acquire(file, gate: gate)
            async let b: Void = acquire(file, gate: gate)
            _ = try await (a, b)
        }
    }

    @Test func concurrentFirstAgentStoreOpenDoesNotFail() async throws {
        for _ in 0..<32 {
            let root = FileManager.default.temporaryDirectory.appending(path: "agent-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "agents.json"), gate = WorkflowFirstLockGate()
            async let a: Void = acquireAgentStore(file, gate: gate)
            async let b: Void = acquireAgentStore(file, gate: gate)
            _ = try await (a, b)
        }
    }

    private func acquire(_ file: URL, gate: WorkflowFirstLockGate) async throws {
        await gate.wait()
        try AgentWorkflowSafePersistence.withStoreLock(file, fileManager: .default) {}
    }
    private func acquireAgentStore(_ file: URL, gate: WorkflowFirstLockGate) async throws {
        await gate.wait()
        _ = try AgentService(storeURL: file)
    }
}
