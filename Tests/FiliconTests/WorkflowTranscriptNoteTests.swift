import Foundation
import Testing
import FiliconAgents
import FiliconDomain
import FiliconPersistence
@testable import FiliconAppServices

@Suite("Reviewed workflow transcript notes", .timeLimit(.minutes(1)))
struct WorkflowTranscriptNoteTests {
    private struct Fixture {
        let root: URL
        let file: URL
        let scope: AgentWorkflowExecutionScope
        let conversation: Conversation
        let repo: ConversationRepository
        let peer: ConversationRepository
        let publication: WorkflowTranscriptNotePublication
        let destination: WorkflowActionDestinationFence
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-note-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let agent = UUID(), scope = AgentWorkflowExecutionScope(), binding = DirectConversationAgentBinding(accountID: "local", agentID: agent)
        var conversation = Conversation(title: "Target", messages: [.init(role: .user, text: "Existing user message")])
        conversation.agentBinding = binding
        let db = root.appending(path: "chats.sqlite3"), repo = try ConversationRepository(databaseURL: db), peer = try ConversationRepository(databaseURL: db)
        try await repo.save([conversation])
        let observation = try #require(try await repo.observeUniqueUnreadState(accountID: "local", agentID: agent))
        let bindingLease = try await repo.leaseUniqueBinding(accountID: "local", agentID: agent, conversationID: conversation.id)
        let json = "{\"conversation_id\":\"\(conversation.id.uuidString)\",\"text\":\"Reviewed note\"}"
        let workflow = try AgentWorkflow(id: "note", agentID: agent, name: "Note", steps: [.action(name: "append_transcript_note", payload: json)]).validated()
        let file = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: file, options: .atomic)
        let workflows = try AgentWorkflowStore(persistenceURL: file)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .appendTranscriptNote,
            payload: json, priorOutputs: [], agentID: agent, generation: 1, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: try #require(try await workflows.verifiedSnapshot().definitionLease))
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let destination = try WorkflowActionDestinationFence(plan: plan, observation: observation, bindingLease: bindingLease)
        let publication = WorkflowTranscriptNotePublication(id: UUID(), conversationID: conversation.id, binding: binding,
                                                            text: "Reviewed note", createdAt: .now)
        return Fixture(root: root, file: file, scope: scope, conversation: conversation, repo: repo, peer: peer,
                       publication: publication, destination: destination)
    }
    private func publish(_ f: Fixture, on repo: ConversationRepository? = nil) async throws -> Conversation {
        let destination = f.destination
        return try await (repo ?? f.repo).publishWorkflowNote(f.publication, recreationToken: destination.recreationToken,
            expectedOwnerVersion: try #require(destination.ownerVersion), commit: { try destination.commitCanonicalWrite($0) })
    }

    @Test func noteIsInertDurableIdempotentAndCannotResurrectAfterDeletion() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try await f.repo.unreadState(conversationID: f.conversation.id)
        let saved = try await publish(f)
        let note = try #require(saved.messages.first { $0.id == f.publication.id })
        #expect(note.role == .system && note.text.isEmpty && note.transcriptCards.count == 1)
        #expect(note.transcriptCards.first?.payload == .notice(.init(title: "Workflow note", message: "Reviewed note")))
        #expect(saved.messages.contains { $0.text == "Existing user message" })
        #expect(try await f.repo.unreadState(conversationID: f.conversation.id) == before)
        #expect(try await publish(f).messages.filter { $0.id == f.publication.id }.count == 1)
        for altered in [
            WorkflowTranscriptNotePublication(id: f.publication.id, conversationID: f.publication.conversationID,
                binding: f.publication.binding, text: "Different note", createdAt: f.publication.createdAt),
            WorkflowTranscriptNotePublication(id: f.publication.id, conversationID: f.publication.conversationID,
                binding: f.publication.binding, text: f.publication.text, createdAt: f.publication.createdAt.addingTimeInterval(1))
        ] {
            let destination = f.destination
            await #expect(throws: (any Error).self) {
                _ = try await f.repo.publishWorkflowNote(altered, recreationToken: destination.recreationToken,
                    expectedOwnerVersion: try #require(destination.ownerVersion), commit: { try destination.commitCanonicalWrite($0) })
            }
        }
        var removed = try #require(try await f.peer.conversation(id: f.conversation.id))
        removed.messages.removeAll { $0.id == f.publication.id }
        try await f.peer.save([removed])
        await #expect(throws: (any Error).self) { _ = try await publish(f) }
        #expect(try await f.peer.conversation(id: f.conversation.id)?.messages.contains { $0.id == f.publication.id } == false)
    }

    @Test(arguments: ["hide", "rebind", "duplicate", "recreate", "account", "definition"])
    func staleAuthorityCannotWriteOrRestoreNote(scenario: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var changed = f.conversation
        switch scenario {
        case "hide": changed.hiddenAt = .now; try await f.peer.save([changed]); try await f.peer.save([f.conversation])
        case "rebind": changed.agentBinding = .init(accountID: "other", agentID: UUID()); try await f.peer.save([changed]); try await f.peer.save([f.conversation])
        case "duplicate":
            var other = Conversation(title: "Duplicate"); other.agentBinding = f.conversation.agentBinding
            try await f.peer.save([f.conversation, other]); try await f.peer.save([f.conversation])
        case "recreate": try await f.peer.delete(id: f.conversation.id); _ = try await f.peer.recreateDeletedConversation(f.conversation)
        case "account": f.scope.invalidate()
        default: try "changed".write(to: f.file, atomically: true, encoding: .utf8)
        }
        await #expect(throws: (any Error).self) { _ = try await publish(f) }
        #expect(try await f.peer.conversation(id: f.conversation.id)?.messages.contains { $0.id == f.publication.id } == false)
    }

    @Test func concurrentInstancesCannotDuplicateSameNote() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        async let first: Conversation? = try? publish(f, on: f.repo)
        async let second: Conversation? = try? publish(f, on: f.peer)
        let results = await [first, second]
        #expect(results.contains { $0 != nil })
        let replayed = try await publish(f)
        #expect(replayed.messages.filter { $0.id == f.publication.id }.count == 1)
    }
}
