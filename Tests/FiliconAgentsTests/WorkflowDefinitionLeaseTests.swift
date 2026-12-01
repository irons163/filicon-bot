import Foundation
import Testing
@testable import FiliconAgents

private actor DefinitionLeaseProbe: AgentWorkflowStepExecutor {
    private(set) var request: AgentWorkflowStepRequest?
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        self.request = request
        return "ok"
    }
}

@Suite("Durable workflow definition leases")
struct WorkflowDefinitionLeaseTests {
    @Test func changedAndRestoredRecipeDoesNotRestoreOldAuthority() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-definition-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "workflows.json")
        let original = try AgentWorkflow(id: "example", name: "Example", steps: [.prompt("Original")]).validated()
        func write(_ workflow: AgentWorkflow) throws {
            let bytes = try AgentWorkflowCodec.serialize(.init(workflows: [workflow], storeRevision: UUID()))
            try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
                // The fixture deliberately omits OS data protection so this
                // definition-lock test also runs while the host is locked.
                try bytes.write(to: url, options: .atomic)
            }
        }
        try write(original)
        let firstStore = try AgentWorkflowStore(persistenceURL: url)
        let firstSnapshot = try await firstStore.verifiedSnapshot()
        let lease = try #require(firstSnapshot.definitionLease)
        #expect(try lease.commit { "committed" } == "committed")
        var changed = original
        changed.steps = [.prompt("Changed")]
        try write(changed)
        var committed = false
        #expect(throws: AgentWorkflowError.concurrentUpdate) { try lease.commit { committed = true } }
        #expect(!committed)
        try write(original)
        #expect(throws: AgentWorkflowError.concurrentUpdate) { try lease.check() }
        let secondStore = try AgentWorkflowStore(persistenceURL: url)
        let fresh = try #require(try await secondStore.verifiedSnapshot().definitionLease)
        try fresh.check()
        #expect(fresh != lease)
    }
    @Test func recoveryIdentityRevalidatesTheExactLibraryAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-definition-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "workflows.json")
        let workflow = try AgentWorkflow(id: "example", name: "Example", steps: [.prompt("private fixture prompt")]).validated()
        func write(_ value: AgentWorkflow) throws {
            let bytes = try AgentWorkflowCodec.serialize(.init(workflows: [value], storeRevision: UUID()))
            try AgentWorkflowSafePersistence.withStoreLock(url, fileManager: .default) {
                try bytes.write(to: url, options: .atomic)
            }
        }
        try write(workflow)
        let original = try AgentWorkflowStore(persistenceURL: url)
        let lease = try #require(try await original.verifiedSnapshot().definitionLease)
        let token = try lease.recoveryIdentity()
        let data = try JSONEncoder().encode(token)
        #expect(!String(decoding: data, as: UTF8.self).contains("private fixture prompt"))
        let reopened = try AgentWorkflowStore(persistenceURL: url)
        let decoded = try JSONDecoder().decode(WorkflowDefinitionRecoveryIdentity.self, from: data)
        let restored = try await reopened.restoreDefinitionRecoveryIdentity(decoded)
        try #require(restored.definitionLease).check()
        var changed = workflow; changed.steps = [.prompt("different")]
        try write(changed)
        try write(workflow)
        do {
            _ = try await reopened.restoreDefinitionRecoveryIdentity(token)
            Issue.record("A changed and restored library must not renew old authority")
        } catch AgentWorkflowError.concurrentUpdate {} catch { Issue.record("Unexpected error: \(error)") }
        #expect(throws: AgentWorkflowError.concurrentUpdate) { try #require(restored.definitionLease).check() }
    }

    @Test func runtimeCarriesTheDispatchDefinitionToTheStep() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-definition-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "workflows.json")
        let workflow = try AgentWorkflow(id: "example", name: "Example", steps: [.prompt("Prompt")]).validated()
        let bytes = try AgentWorkflowCodec.serialize(.init(workflows: [workflow], storeRevision: UUID()))
        try bytes.write(to: url, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: url)
        let snapshot = try await store.verifiedSnapshot()
        let definition = try #require(snapshot.definitionLease)
        let probe = DefinitionLeaseProbe(), runtime = AgentWorkflowRuntime(executor: probe)
        let run = await runtime.runManual(workflow, library: snapshot.workflows, definitionLease: definition)
        #expect(run.status == .succeeded)
        let request = try #require(await probe.request)
        #expect(request.definitionLease == definition)
        try #require(request.definitionLease).check()
    }

    @Test func actionCommitRequiresBothLiveLifecycleAndUnchangedDefinition() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-definition-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "workflows.json"), agent = UUID()
        let json = #"{"title":"Title","body":"Body"}"#
        let workflow = try AgentWorkflow(id: "example", agentID: agent, name: "Example", steps: [.action(name: "notify", payload: json)]).validated()
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow], storeRevision: UUID())).write(to: url, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: url)
        let definition = try #require(try await store.verifiedSnapshot().definitionLease)
        let scope = AgentWorkflowExecutionScope()
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .notify, payload: json,
            priorOutputs: [], agentID: agent, generation: 1, stepIndex: 0, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: definition)
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        #expect(try plan.commitFenced { 7 } == 7)
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow], storeRevision: UUID())).write(to: url, options: .atomic)
        #expect(throws: AgentWorkflowError.concurrentUpdate) { try plan.commitFenced { 8 } }
        scope.invalidate()
        #expect(throws: CancellationError.self) { try plan.commitFenced { 9 } }
        var missing = request; missing.definitionLease = nil
        let replacementScope = AgentWorkflowExecutionScope()
        missing.executionLease = try replacementScope.capture()
        let unbound = try AgentWorkflowActionReviewPlan(accountID: "local", request: missing)
        #expect(throws: AgentWorkflowActionPayloadError.invalid) { try unbound.commitFenced { 10 } }
    }

}
