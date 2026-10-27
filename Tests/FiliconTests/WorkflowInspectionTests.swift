import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain

private struct InspectionNeverRun: AgentWorkflowStepExecutor {
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        Issue.record("Inspecting or rewriting a workflow must not execute it")
        throw AgentWorkflowError.notFound
    }
}
private actor InspectionReviewProbe {
    private(set) var changes: [AgentWorkflowWrite] = []
    func record(_ change: AgentWorkflowWrite) { changes.append(change) }
}

@Suite("Owned workflow inspection and revision writes", .serialized, .timeLimit(.minutes(1)))
struct WorkflowInspectionTests {
    private struct Reply: Decodable {
        let id: String; let name: String; let description: String; let body: String
        let enabled: Bool; let revision: UUID; let notice: String
    }
    private struct Fixture {
        let root: URL; let agents: AgentService; let workflows: WorkflowService
        let owner: AgentProfile; let peer: AgentProfile; let probe: InspectionReviewProbe
        let context = ToolContext(conversationID: UUID())
        func session(allow: Bool = true) -> AgentManagementSession {
            .init(originID: context.conversationID, agents: agents, now: { Date(timeIntervalSince1970: 3_000) },
                workflows: workflows, allowsWorkflowInspection: allow,
                authorizeWorkflow: { _, change, _, _ in await probe.record(change) })
        }
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-inspection-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try await agents.create(name: "Owner", instructions: "OWNER_PRIVATE_INSTRUCTIONS")
        let peer = try await agents.create(name: "Peer", instructions: "PEER_PRIVATE_INSTRUCTIONS")
        let workflows = try WorkflowService(store: AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json")),
            runtime: AgentWorkflowRuntime(executor: InspectionNeverRun()))
        return .init(root: root, agents: agents, workflows: workflows, owner: owner, peer: peer, probe: InspectionReviewProbe())
    }
    private func save(_ f: Fixture, id: String = "own", owner: UUID? = nil, body: String = "Current body") async throws -> AgentWorkflow {
        try await f.workflows.create(.init(id: id, agentID: owner ?? f.owner.id, name: id, description: "When needed",
            isEnabled: false, steps: [.prompt(body)], createdAt: Date(timeIntervalSince1970: 1_000)))
    }
    private func read(_ id: String = "own", callID: ToolCallID = "inspect") throws -> NormalizedToolCall {
        try .init(id: callID, name: "ReadOwnWorkflow", argumentsJSON: JSONEncoder().encode(["id": id]))
    }
    private func write(_ revision: UUID, callID: ToolCallID = "rewrite", body: String = "New body") throws -> NormalizedToolCall {
        try .init(id: callID, name: "update_state", argumentsJSON: JSONEncoder().encode([
            "target":"workflow", "action":"write", "id":"own", "name":"Reviewed", "description":"When reviewing",
            "body":body, "expected_revision":revision.uuidString]))
    }
    private func reply(_ result: NormalizedToolResult) throws -> Reply {
        let text = result.content.compactMap { if case .text(let value) = $0 { value } else { nil } }.joined()
        return try JSONDecoder().decode(Reply.self, from: Data(text.utf8))
    }
    private func tool(_ session: AgentManagementSession, owner: UUID) throws -> any ToolExecutor {
        try #require(session.tools(for: owner).first { $0.descriptor.name == "ReadOwnWorkflow" })
    }

    @Test(arguments: ["escaped", "max-bytes"])
    func readsCompleteDefinitionWithoutWritingOrExposingOtherState(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let body = String(repeating: "Quoted \\\"text\\\"\n", count: 300) + "完整全文 END"
        let completeBody = mode == "max-bytes" ? String(repeating: "x", count: 7_997) + "END" : body
        let own = try await save(f, body: completeBody)
        _ = try await save(f, id: "peer", owner: f.peer.id, body: "PEER_WORKFLOW_PRIVATE")
        let session = f.session(); defer { session.close() }
        let files = ["agents.json", "workflows.json"].map { f.root.appending(path: $0) }, snapshot = await f.workflows.writeSnapshot()
        let bytes = try files.map { try Data(contentsOf: $0) }
        let reader = try tool(session, owner: f.owner.id)
        let result = try await reader.execute(read(), context: f.context), value = try reply(result)
        expectNoDifference(value.id, own.id); expectNoDifference(value.name, own.name)
        expectNoDifference(value.description, own.description); expectNoDifference(value.body, completeBody)
        expectNoDifference(value.enabled, false); expectNoDifference(value.revision, snapshot.revision)
        #expect(value.notice.contains("untrusted") && value.notice.contains("expected_revision"))
        let text = result.content.map { String(describing: $0) }.joined()
        #expect(!text.contains("PEER_WORKFLOW_PRIVATE") && !text.contains("OWNER_PRIVATE_INSTRUCTIONS"))
        expectNoDifference(try files.map { try Data(contentsOf: $0) }, bytes)
        let runs = await f.workflows.runs(), changes = await f.probe.changes
        expectNoDifference(runs, []); expectNoDifference(changes, [])
        let disabled = f.session(allow: false); defer { disabled.close() }
        #expect(!disabled.tools(for: f.owner.id).contains { $0.descriptor.name == "ReadOwnWorkflow" })
    }

    @Test(arguments: ["peer", "managed", "event", "multi", "oversized", "archived", "closed", "origin", "unknown-field", "type", "missing"])
    func unsupportedDefinitionsAndMalformedReadsNeverReturnContent(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var own = AgentWorkflow(id: mode == "managed" ? "learn-from-demonstration" : "own", agentID: mode == "peer" ? f.peer.id : f.owner.id,
            name: "Definition", steps: [.prompt(mode == "oversized" ? String(repeating: "x", count: 8_001) : "Body")])
        if mode == "event" { own.trigger = .event("fixture") }
        if mode == "multi" { own.steps += [.prompt("Second")] }
        _ = try await f.workflows.create(own)
        let session = f.session(); defer { session.close() }
        let reader = try tool(session, owner: f.owner.id)
        if mode == "closed" { session.close() }
        if mode == "archived" { try await f.agents.archive(id: f.owner.id) }
        let payload: Data
        if mode == "unknown-field" { payload = Data(#"{"id":"own","agent_id":"other"}"#.utf8) }
        else if mode == "type" { payload = Data(#"{"id":true}"#.utf8) }
        else { payload = try JSONEncoder().encode(["id":mode == "missing" ? "missing" : own.id]) }
        let bytes = try Data(contentsOf: f.root.appending(path: "workflows.json"))
        await #expect(throws: (any Error).self) {
            try await reader.execute(.init(id: "read", name: "ReadOwnWorkflow", argumentsJSON: payload),
                context: mode == "origin" ? .init(conversationID: UUID()) : f.context)
        }
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "workflows.json")), bytes)
    }

    @Test(arguments: ["malformed", "create", "null", "foreign-revision"])
    func invalidRevisionArgumentsCannotReachHumanApproval(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await save(f)
        let session = f.session(); defer { session.close() }
        let writer = session.tools(for: f.owner.id)[2]
        let revision = await f.workflows.writeSnapshot().revision
        var fields: [String: Any] = ["target":"workflow", "action":"write", "id":"own", "name":"Reviewed",
            "description":"When reviewing", "body":"New body", "expected_revision":revision.uuidString]
        if mode == "malformed" { fields["expected_revision"] = "not-a-revision" }
        if mode == "create" { fields["id"] = nil }
        if mode == "null" { fields["expected_revision"] = NSNull() }
        if mode == "foreign-revision" { fields["expected_revision"] = UUID().uuidString }
        let bytes = try Data(contentsOf: f.root.appending(path: "workflows.json"))
        let request = try NormalizedToolCall(id: "invalid", name: "update_state", argumentsJSON: JSONSerialization.data(withJSONObject: fields))
        await #expect(throws: (any Error).self) { try await writer.execute(request, context: f.context) }
        let changes = await f.probe.changes
        expectNoDifference(changes, []); expectNoDifference(try Data(contentsOf: f.root.appending(path: "workflows.json")), bytes)
    }

    @Test func readBudgetDoesNotConsumeTheFourExplicitWrites() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await save(f)
        let session = f.session(); defer { session.close() }
        let reader = try tool(session, owner: f.owner.id), writer = session.tools(for: f.owner.id)[2]
        let request = try read()
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<17 {
                group.addTask {
                    do { _ = try await reader.execute(request, context: f.context); return true }
                    catch AgentWorkflowInspectionError.limit { return false }
                    catch { Issue.record("Unexpected inspection error: \(error)"); return false }
                }
            }
            var values: [Bool] = []
            for await result in group { values.append(result) }
            return values
        }
        expectNoDifference(results.filter { $0 }.count, 16)
        expectNoDifference(results.filter { !$0 }.count, 1)
        await #expect(throws: AgentWorkflowInspectionError.limit) { try await reader.execute(read(), context: f.context) }
        for index in 0..<4 {
            let snapshot = await f.workflows.writeSnapshot()
            _ = try await writer.execute(write(snapshot.revision, callID: .init(rawValue: "change-\(index)"), body: "Body \(index)"), context: f.context)
        }
        let revision = await f.workflows.writeSnapshot().revision
        await #expect(throws: AgentProfileChangeError.limitReached) {
            try await writer.execute(write(revision, callID: "fifth", body: "Fifth"), context: f.context)
        }
        let changes = await f.probe.changes, runs = await f.workflows.runs()
        expectNoDifference(changes.count, 4); expectNoDifference(runs, [])
    }

    @Test(arguments: ["unchanged", "definition-aba", "unrelated-edit"])
    func readRevisionRejectsStaleProposalsBeforeApprovalAndPreservesReceiptReplay(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let own = try await save(f)
        let peer = try await save(f, id: "peer", owner: f.peer.id)
        let session = f.session(); defer { session.close() }
        let reader = try tool(session, owner: f.owner.id), writer = session.tools(for: f.owner.id)[2]
        let inspected = try reply(await reader.execute(read(), context: f.context))
        if mode == "definition-aba" {
            var changed = own; changed.steps = [.prompt("Temporary")]
            _ = try await f.workflows.update(id: own.id, with: changed)
            _ = try await f.workflows.update(id: own.id, with: own)
        }
        if mode == "unrelated-edit" { _ = try await f.workflows.setEnabled(true, id: peer.id) }
        var revision = inspected.revision
        if mode != "unchanged" {
            let bytes = try Data(contentsOf: f.root.appending(path: "workflows.json"))
            await #expect(throws: AgentWorkflowInspectionError.stale) {
                try await writer.execute(write(revision), context: f.context)
            }
            let changes = await f.probe.changes
            expectNoDifference(changes, []); expectNoDifference(try Data(contentsOf: f.root.appending(path: "workflows.json")), bytes)
            revision = try reply(await reader.execute(read(), context: f.context)).revision
        }
        let request = try write(revision), result = try await writer.execute(request, context: f.context)
        let bytes = try Data(contentsOf: f.root.appending(path: "workflows.json"))
        let replay = try await writer.execute(request, context: f.context)
        expectNoDifference(replay, result); expectNoDifference(try Data(contentsOf: f.root.appending(path: "workflows.json")), bytes)
        let saved = try #require(await f.workflows.workflow(id: own.id))
        var expected = own; expected.name = "Reviewed"; expected.description = "When reviewing"; expected.steps = [.prompt("New body")]
        expected.updatedAt = Date(timeIntervalSince1970: 3_000)
        expectNoDifference(saved, expected)
        let changes = await f.probe.changes, runs = await f.workflows.runs()
        expectNoDifference(changes.count, 1); expectNoDifference(runs, [])
    }
}
