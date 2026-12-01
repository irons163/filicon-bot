import Foundation
import Darwin
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain

@Suite("Workflow direct consent", .timeLimit(.minutes(1)))
struct WorkflowDirectBindingTests {
    private let owner = UUID(uuidString: "00000000-0000-0000-0000-000000000091")!
    private let date = Date(timeIntervalSince1970: 1_000)
    private func values() throws -> (AgentWorkflow, AgentWorkflow, AgentProfile, Conversation, WorkflowDirectSessionBinding) {
        let profile = AgentProfile(id: owner, name: "Owner", instructions: "PERSONA")
        let reference = AgentWorkflow(id: "referenced", name: "Reference", steps: [.prompt("REFERENCE_RECIPE")], createdAt: date)
        let workflow = AgentWorkflow(id: "primary", agentID: owner, name: "Primary",
            steps: [.prompt("sand-workflow:referenced"), .prompt("SECOND_STEP")], createdAt: date)
        var conversation = Conversation(title: "Reviewed")
        conversation.agentBinding = .init(accountID: "local", agentID: owner)
        let binding = try WorkflowDirectSessionBinding(workflow: workflow, references: [reference], accountID: "local",
            conversation: conversation, profile: profile, reviewedAt: date)
        return (workflow, reference, profile, conversation, binding)
    }
    @Test(arguments: ["step", "reference", "description", "enabled", "account", "persona", "binding", "model", "reasoning"])
    func reviewCoversRecipeReferencesAndIdentity(change: String) throws {
        var (workflow, reference, profile, conversation, binding) = try values()
        #expect(binding.matches(workflow: workflow, references: [reference], accountID: "local", conversation: conversation, profile: profile))
        var account = "local"
        switch change {
        case "step": workflow.steps[1] = .prompt("UNREVIEWED_STEP")
        case "reference": reference.steps = [.prompt("UNREVIEWED_REFERENCE")]
        case "description": workflow.description = "NEW_DESCRIPTION"
        case "enabled": workflow.isEnabled = false
        case "account": account = "other"
        case "persona": profile.instructions = "OTHER_PERSONA"
        case "binding": conversation.agentBinding = .init(accountID: "local", agentID: UUID())
        case "model": conversation.modelID = "other"
        default: conversation.reasoningEffort = .high
        }
        #expect(!binding.matches(workflow: workflow, references: [reference], accountID: account, conversation: conversation, profile: profile))
    }
    @Test func consentIsPrivateDurableCASAndLeaseFenced() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-consent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "consent.json"), (_, _, _, _, binding) = try values()
        let first = try WorkflowDirectSessionBindingStore(url: url), second = try WorkflowDirectSessionBindingStore(url: url)
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        try await first.save(binding, replacing: nil, lease: lease)
        let readBySecond = try await second.list()
        expectNoDifference(readBySecond, [binding])
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        expectNoDifference(permissions?.intValue, 0o600)
        await #expect(throws: WorkflowDirectSessionError.reviewRequired) { try await second.save(binding, replacing: nil, lease: lease) }
        scope.invalidate()
        await #expect(throws: CancellationError.self) { try await first.revoke(binding, lease: lease) }
        let preserved = try await first.list()
        expectNoDifference(preserved, [binding])
        try await second.revoke(binding, lease: scope.capture())
        let revoked = try await first.list()
        expectNoDifference(revoked, [])
    }
    @Test func legacyBindingAndItsByteIdenticalReplacementHaveDifferentRecoveryIdentities() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-session-revision-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "consent.json"), (_, _, _, _, binding) = try values()
        try JSONEncoder().encode([binding]).write(to: url)
        let store = try WorkflowDirectSessionBindingStore(url: url)
        let lease = try AgentWorkflowExecutionScope().capture()
        let identity = try await store.captureRecoveryIdentity(workflowID: binding.workflowID, expected: binding, lease: lease)
        #expect(try JSONDecoder().decode([WorkflowDirectSessionBinding].self, from: Data(contentsOf: url)) == [binding])
        let reopened = try WorkflowDirectSessionBindingStore(url: url)
        try reopened.commitRecoveryIdentities([identity]) {}
        try await reopened.revoke(binding, lease: lease)
        try await reopened.save(binding, replacing: nil, lease: lease)
        #expect(throws: WorkflowDirectSessionError.reviewRequired) {
            try store.commitRecoveryIdentities([identity]) { Issue.record("Old identity authorized a replacement") }
        }
        let current = try await reopened.captureRecoveryIdentity(workflowID: binding.workflowID, expected: binding, lease: lease)
        #expect(current != identity)
        try store.commitRecoveryIdentities([current]) {}
    }

    @Test func versionTwoMigratesToLegacyReadableFileWithoutRevokingCurrentIdentities() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-session-v2-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "consent.json"), (_, _, _, _, binding) = try values()
        let bound = WorkflowSessionRecoveryIdentity(workflowID: binding.workflowID, bindingID: binding.id, revision: UUID())
        let absent = WorkflowSessionRecoveryIdentity(workflowID: "absent", bindingID: nil, revision: UUID())
        let encodedBindings = try JSONSerialization.jsonObject(with: JSONEncoder().encode([binding]))
        try JSONSerialization.data(withJSONObject: [
            "version": 2, "bindings": encodedBindings,
            "revisions": [bound.workflowID: bound.revision.uuidString, absent.workflowID: absent.revision.uuidString],
        ]).write(to: url)

        let store = try WorkflowDirectSessionBindingStore(url: url)
        #expect(try JSONDecoder().decode([WorkflowDirectSessionBinding].self, from: Data(contentsOf: url)) == [binding])
        try store.commitRecoveryIdentities([bound, absent]) {}
        let reopened = try WorkflowDirectSessionBindingStore(url: url)
        try reopened.commitRecoveryIdentities([bound, absent]) {}
    }

    @Test(arguments: [false, true])
    func legacyReplacementAndInPlaceModificationInvalidatePreviouslyCapturedRevisions(legacyReplacement: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-session-replacement-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "consent.json"), (_, _, _, _, binding) = try values()
        let store = try WorkflowDirectSessionBindingStore(url: url)
        let lease = try AgentWorkflowExecutionScope().capture()
        try await store.save(binding, replacing: nil, lease: lease)
        let bound = try await store.captureRecoveryIdentity(workflowID: binding.workflowID, expected: binding, lease: lease)
        let absent = try await store.captureRecoveryIdentity(workflowID: "absent", expected: nil, lease: lease)
        let bytes = try Data(contentsOf: url)
        if legacyReplacement {
            // The rc.25 writer encodes the array in a new file and renames it
            // over the visible file. The same bytes do not restore authority.
            let replacement = root.appending(path: "legacy.tmp")
            try bytes.write(to: replacement, options: .withoutOverwriting)
            let replaced = rename(replacement.path, url.path)
            try #require(replaced == 0)
            #expect(try Data(contentsOf: url) == bytes)
        } else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0x0A]))
        }

        let reopened = try WorkflowDirectSessionBindingStore(url: url)
        let bindings = try await reopened.list()
        #expect(bindings == [binding])
        for identity in [bound, absent] {
            #expect(throws: WorkflowDirectSessionError.reviewRequired) {
                try reopened.commitRecoveryIdentities([identity]) { Issue.record("A previous revision authorized new bytes") }
            }
        }
        let current = try await reopened.captureRecoveryIdentity(workflowID: binding.workflowID, expected: binding, lease: lease)
        #expect(current != bound)
        try reopened.commitRecoveryIdentities([current]) {}
    }

    @Test func replacingConsentFileWithSymlinkIsRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-consent-link-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appending(path: "consent.json"), target = root.appending(path: "untouched.json")
        let store = try WorkflowDirectSessionBindingStore(url: url), (_, _, _, _, binding) = try values()
        try Data("[]".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        await #expect(throws: WorkflowDirectSessionError.unavailable) { try await store.save(binding, replacing: nil, lease: AgentWorkflowExecutionScope().capture()) }
        expectNoDifference(try String(contentsOf: target, encoding: .utf8), "[]")
    }
    @Test func combiningOriginalLeasesNeverRecapturesRevokedAuthority() throws {
        let host = AgentWorkflowExecutionScope(), run = AgentWorkflowExecutionScope()
        let hostLease = try host.capture(), runLease = try run.capture()
        let combined = try hostLease.inheriting(runLease)
        run.invalidate()
        #expect(throws: CancellationError.self) { try combined.check() }
        #expect(throws: CancellationError.self) { try hostLease.inheriting(runLease) }
        let fresh = try host.capture().inheriting(run.capture())
        host.suspend(); host.resume()
        #expect(throws: CancellationError.self) { try fresh.commit { Issue.record("A stale combined lease cannot commit") } }
    }
    @Test func aNewAccountCannotOverwriteAnExistingWorkflowGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "workflow-consent-account-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let (workflow, reference, profile, conversation, binding) = try values()
        let store = try WorkflowDirectSessionBindingStore(url: root.appending(path: "consent.json"))
        let lease = try AgentWorkflowExecutionScope().capture()
        try await store.save(binding, replacing: nil, lease: lease)
        var otherConversation = conversation
        otherConversation.agentBinding = .init(accountID: "other", agentID: profile.id)
        let other = try WorkflowDirectSessionBinding(workflow: workflow, references: [reference], accountID: "other",
            conversation: otherConversation, profile: profile)
        await #expect(throws: WorkflowDirectSessionError.anotherAccount) { try await store.save(other, replacing: binding, lease: lease) }
        let unchanged = try await store.list()
        expectNoDifference(unchanged, [binding])
    }
}
