import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor WorkflowReadGate {
    private(set) var inspectedBody: String?
    private(set) var resultFailed: Bool?
    private var continuation: CheckedContinuation<Void, Never>?
    func hold(body: String) async {
        inspectedBody = body
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
    func result(_ failed: Bool) { resultFailed = failed }
}
private struct InspectingWorkflowProvider: InteractiveToolProvider {
    let workflowID: String
    let original: String
    let replacement: String
    let gate: WorkflowReadGate
    let descriptor = ProviderDescriptor(id: "workflow-inspection", displayName: "Workflow inspection fixture", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> { AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) } }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    #expect(request.tools.contains { $0.name == "ReadOwnWorkflow" })
                    let read = try await executeTool(.init(id: "inspect", name: "ReadOwnWorkflow", argumentsJSON: JSONEncoder().encode(["id":workflowID])))
                    #expect(!read.isError)
                    let text = read.content.compactMap { if case .text(let value) = $0 { value } else { nil } }.joined()
                    let fields = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                    let body = try #require(fields["body"] as? String), revision = try #require(fields["revision"] as? String)
                    expectNoDifference(body, original)
                    #expect(!text.contains("PEER_PRIVATE_BODY") && !text.contains("OWNER_PRIVATE_PERSONA"))
                    await gate.hold(body: body)
                    let update = try await executeTool(.init(id: "rewrite", name: "update_state", argumentsJSON: JSONEncoder().encode([
                        "target":"workflow", "action":"write", "id":workflowID, "expected_revision":revision,
                        "name":"Reviewed workflow", "description":"Use during review", "body":replacement])))
                    await gate.result(update.isError)
                    continuation.yield(.textDelta("PASS")); continuation.yield(.completed(.stop)); continuation.finish()
                } catch { await gate.result(true); continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Inspect then rewrite workflows in native hosts", .serialized, .timeLimit(.minutes(1)))
struct WorkflowInspectionAppTests {
    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await condition())
    }
    @Test(arguments: ["group", "direct", "mailbox"], ["approve", "deny", "stop", "account", "stale-before", "stale-after"])
    func readThenFullRewriteRequiresAnUnchangedLibraryAndFreshHumanApproval(route: String, mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-inspection-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false), gate = WorkflowReadGate()
        await model.bootstrap()
        let original = String(repeating: "Review existing steps.\n", count: 80) + "OLD_END"
        let replacement = original + "\nApply the requested change. NEW_END"
        await model.registry.register(InspectingWorkflowProvider(workflowID: "owned", original: original, replacement: replacement, gate: gate))
        let owner = try #require(await model.createAgent(name: "Owner", summary: "", instructions: "OWNER_PRIVATE_PERSONA", providerID: "workflow-inspection", modelID: "test"))
        let peer = try #require(await model.createAgent(name: "Peer", summary: "", instructions: "", providerID: "workflow-inspection", modelID: "test"))
        let workflow = AgentWorkflow(id: "owned", agentID: owner.id, name: "Current workflow", description: "Existing procedure", isEnabled: false, steps: [.prompt(original)])
        #expect(await model.saveWorkflow(workflow))
        #expect(await model.saveWorkflow(.init(id: "peer", agentID: peer.id, name: "Peer workflow", steps: [.prompt("PEER_PRIVATE_BODY")])))
        let before = model.workflows
        var groupTask: Task<Void, Never>?
        var origin: UUID
        if route == "group" {
            #expect(await model.createGroup(name: "Workflow review", summary: "", memberIDs: [owner.id, peer.id]))
            origin = try #require(model.groups.first?.id)
            let groupID = origin
            groupTask = Task { await model.sendGroupMessage(groupID: groupID, text: "@Owner inspect your workflow and propose the requested change") }
        } else if route == "direct" {
            origin = try #require(await model.addConversation(agentID: owner.id))
            await model.refreshModels()
            model.draft = "Inspect your workflow and propose the requested change"; model.send()
        } else {
            #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: "Inspect your workflow and propose the requested change"))
            origin = try #require(model.runningAgentMessageScopes.first)
        }
        try await waitUntil { await gate.inspectedBody != nil }
        expectNoDifference(model.workflows, before)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        if mode == "stale-before" { await model.setWorkflowEnabled(id: "peer", enabled: false) }
        await gate.release()
        if mode != "stale-before" {
            try await waitUntil { !model.pendingAutoReviewApprovals.isEmpty }
            let approval = try #require(model.pendingAutoReviewApprovals.first)
            let metadata = approval.action.context.metadata
            expectNoDifference(metadata["agentWorkflowBody"], replacement)
            expectNoDifference(metadata["previousAgentWorkflowBody"], original)
            expectNoDifference(metadata["agentWorkflowEnabled"], "false")
            #expect(model.workflows.first { $0.id == workflow.id }?.steps == workflow.steps)
            if mode == "stop" {
                if route == "group" { await model.stopGroup(id: origin) }
                else if route == "direct" { model.selection = origin; model.cancel() }
                else { await model.stopAgentMessages(scopeID: origin) }
            } else if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
            else {
                if mode == "stale-after" { await model.setWorkflowEnabled(id: "peer", enabled: false) }
                await model.resolveGroupApproval(approval, groupID: origin, approve: mode != "deny")
            }
        }
        await groupTask?.value
        try await waitUntil { model.runningGroups.isEmpty && model.runningAgentMessageScopes.isEmpty && !model.running.contains(origin) }
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        let saved = try #require(model.workflows.first { $0.id == workflow.id })
        expectNoDifference(saved.steps, mode == "approve" ? [.prompt(replacement)] : workflow.steps)
        expectNoDifference(saved.agentID, workflow.agentID)
        expectNoDifference(saved.trigger, workflow.trigger)
        expectNoDifference(saved.isEnabled, false)
        let stored = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let reopened = await stored.get(workflow.id)
        expectNoDifference(reopened?.steps, saved.steps)
        let runHistory = try AgentWorkflowRunPersistenceProbe(root: root)
        #expect(!runHistory.hasRuns)
        expectNoDifference(model.workflowRuns, [])
        let failed = await gate.resultFailed
        expectNoDifference(failed, mode != "approve")
    }
}

private struct AgentWorkflowRunPersistenceProbe {
    let hasRuns: Bool
    init(root: URL) throws {
        let file = root.appending(path: "runs.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            hasRuns = (object["runs"] as? [Any])?.isEmpty != true
        } else { hasRuns = false }
    }
}
