import AppKit
import SwiftUI
import Foundation
import Security
import Testing
import CustomDump
@testable import Filicon
import FiliconAgents
import FiliconDomain
import FiliconProviderKit
import FiliconAutoReview
import FiliconAutomations
import FiliconChannels
import FiliconAppServices
import FiliconLocalTools
import FiliconComputer

private final class ChannelStoreWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private let failAt: Int
    init(failAt: Int) { self.failAt = failAt }
    func inject() throws {
        let shouldFail = lock.withLock { writes += 1; return writes == failAt }
        if shouldFail { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class ChannelCreationWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var armed = true
    private var waiting = false
    var isWaiting: Bool { lock.withLock { waiting } }
    func checkpoint() {
        let shouldWait = lock.withLock { let value = armed; armed = false; waiting = value; return value }
        if shouldWait { signal.wait() }
    }
    func release() { signal.signal() }
}

private actor AvatarHTTPFixture: RemoteHTTPTransport {
    private(set) var requests: [URLRequest] = []
    let corrupt: Bool
    let paused: Bool
    private var release: CheckedContinuation<Void, Never>?
    init(corrupt: Bool = false, paused: Bool = false) { self.corrupt = corrupt; self.paused = paused }
    func resume() { release?.resume(); release = nil }
    func data(for request: URLRequest, exactOrigin: String, maximumBytes: Int) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if paused { await withCheckedContinuation { release = $0 } }
        let bytes = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="green"/></svg>"#.utf8)
        struct Envelope: Encodable { let data: Data; let descriptor: RemoteFileDescriptor }
        let data = try JSONEncoder().encode(Envelope(data: bytes,
            descriptor: .init(size: bytes.count, sha256: corrupt ? String(repeating: "0", count: 64) : RemoteFileTransfer.sha256(bytes))))
        let declaration = RemoteIsolationDeclaration(identity: "avatar-fixture", sessionGeneration: 1,
            filesystem: .init(root: "/workspace", writableRoots: ["/workspace"]),
            resourceCaps: RemoteIsolationPolicy.conservative.maximumResourceCaps)
        let headers = [HTTPSRemoteComputerBackend.isolationDeclarationHeader: try JSONEncoder().encode(declaration).base64EncodedString()]
        let url = try #require(request.url)
        return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)))
    }
}

private struct ManagingAgentProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "management-fixture", displayName: "Profile fixture", requiresAPIKey: false)
    let run: @Sendable (InferenceRequest, @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async throws -> String
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.textDelta(try await run(request, executeTool)))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor ManagementWakeProbe {
    var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

@Suite("Agent profile tools app integration", .timeLimit(.minutes(1)))
@MainActor struct AgentManagementAppIntegrationTests {
    private func fixture(runtime: LocalToolRuntime? = nil) async throws -> (URL, AppModel, UUID, AgentProfile, AgentProfile) {
        let root = TestScratch.directory.appending(path: "filicon-profile-app-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime)
        let sender = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "ENGINEER_PRIVATE_PERSONA",
                                                          providerID: "management-fixture", modelID: "test"))
        let target = try #require(await model.createAgent(name: "Designer", summary: "Visual review", instructions: "DESIGNER_PRIVATE_PERSONA",
                                                          providerID: "management-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Implementation", summary: "", memberIDs: [sender.id]))
        await model.reloadWorkspaceData()
        await model.setAutoReviewEnabled(true)
        await model.setAutoReviewRules(allow: ["CreateAgent", "UpdateAgent", "update_state", "SendToAgent"], ask: [])
        return (root, model, try #require(model.groups.first?.id), sender, target)
    }
    private func pending(_ model: AppModel, tool: String) async throws -> PendingApproval {
        for _ in 0..<1_000 {
            if let value = model.pendingAutoReviewApprovals.first(where: { $0.action.context.metadata["tool"] == tool }) { return value }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw PendingApprovalError.stale("No \(tool) approval appeared")
    }
    private func waitForMailbox(_ model: AppModel) async throws {
        for _ in 0..<1_000 {
            if model.runningAgentMessageScopes.isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw PendingApprovalError.stale("Mailbox execution did not finish")
    }
    private func channelFixture(mailbox: Bool = false) async throws -> (URL, AppModel, UUID, AgentProfile, AgentProfile, ChannelConnection, ChannelConnection) {
        let (root, _, groupID, sender, recipient) = try await fixture()
        let owner = mailbox ? recipient : sender
        let peer = mailbox ? sender : recipient
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let own = ChannelConnection(connectorID: "slack", displayName: "Workspace connection", accountLabel: "C_FIXTURE",
            secretReference: "keychain://channels/SECRET_MARKER", enabled: false, agentID: owner.id)
        let other = ChannelConnection(connectorID: "slack", displayName: "PEER_CHANNEL_MARKER",
            secretReference: own.secretReference, enabled: false, agentID: peer.id)
        try await service.saveConnection(own); try await service.saveConnection(other)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        return (root, model, groupID, sender, recipient, own, other)
    }

    private func storedProjects(_ root: URL) throws -> [AgentProject] {
        struct Saved: Decodable { let projects: [AgentProject]? }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(Saved.self, from: Data(contentsOf: root.appending(path: "agents.json"))).projects ?? []
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "archive", "delete", "binding", "unbound"],
          ["CreateAgent", "UpdateAgent", "memory", "own-and-delegate"])
    func directManagementRequiresLiveBindingAndFullPreview(mode: String, operation: String) async throws {
        let (root, model, _, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = ["memory", "own-and-delegate"].contains(operation) ? "update_state" : operation
        let detail = String(repeating: "Accessible layout. ", count: 90) + "END_OF_APPROVED_DETAIL"
        await model.registry.register(ManagingAgentProvider { request, execute in
            if request.messages.last?.text.hasPrefix("Incoming peer message") == true { return "PASS" }
            expectNoDifference(request.tools.contains { $0.name == "CreateAgent" }, mode != "unbound")
            expectNoDifference(request.tools.contains { $0.name == "UpdateAgent" }, mode != "unbound")
            let args: [String: String]
            switch operation {
            case "CreateAgent": args = ["name": "Writer", "description": detail]
            case "UpdateAgent": args = ["agent_id": peer.id.uuidString, "name": "Reviewer", "description": detail]
            case "own-and-delegate": args = ["target": "profile", "action": "set", "name": "Lead engineer", "description": detail]
            default: args = ["target": "memory", "action": "write", "fact": "Use accessible layouts"]
            }
            let result = try await execute(.init(id: "manage", name: ToolName(rawValue: tool),
                argumentsJSON: JSONEncoder().encode(args)))
            expectNoDifference(result.isError, mode != "approve")
            if operation == "own-and-delegate", !result.isError {
                let delegated = try await execute(.init(id: "delegate-after-rename", name: "SendToAgent",
                    argumentsJSON: JSONEncoder().encode(["recipientID": peer.id.uuidString, "message": "Review contrast"])))
                #expect(!delegated.isError)
            }
            return "Finished"
        })
        await model.bootstrap()
        let id = try #require(await model.addConversation(agentID: owner.id))
        if mode == "unbound", let ci = model.conversations.firstIndex(where: { $0.id == id }) {
            model.conversations[ci].agentBinding = nil
        }
        model.draft = "Apply the requested change"
        model.send()
        if mode != "unbound" {
            let approval = try await pending(model, tool: tool)
            let card = try #require(model.conversations.first(where: { $0.id == id })?.messages.flatMap(\.transcriptCards)
                .first(where: { if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false }))
            let preview = try #require(model.directManagementApproval(card: card, conversationID: id))
            expectNoDifference(preview.action.context.metadata[operation == "memory" ? "agentMemoryFact" : "agentDescription"],
                operation == "memory" ? "Use accessible layouts" : detail)
            #expect(model.directManagementApproval(card: card, conversationID: UUID()) == nil)
            expectNoDifference(model.agents.count, 2)
            expectNoDifference(model.agents.first(where: { $0.id == peer.id })?.name, peer.name)
            if mode == "stop" { model.cancel() }
            if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
            if mode == "archive" { await model.archiveAgent(id: owner.id) }
            if mode == "delete" { model.deleteConversation(id: id) }
            if mode == "binding", let ci = model.conversations.firstIndex(where: { $0.id == id }) {
                model.conversations[ci].agentBinding = .init(accountID: "local", agentID: peer.id)
            }
            if !["approve", "deny"].contains(mode) {
                #expect(model.directManagementApproval(card: card, conversationID: id) == nil)
            }
            model.handleTranscriptCardIntent(mode == "deny" ? .rejectReview(reviewID: approval.id) : .approveReview(reviewID: approval.id))
            if operation == "own-and-delegate", mode == "approve" {
                let delegation = try await pending(model, tool: "SendToAgent")
                expectNoDifference(model.agents.first(where: { $0.id == owner.id })?.name, "Lead engineer")
                expectNoDifference(model.agentMessages.count, 0)
                model.handleTranscriptCardIntent(.approveReview(reviewID: delegation.id))
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while model.running.contains(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.running.contains(id))
        let saved = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profiles = await saved.list(includeArchived: true)
        expectNoDifference(profiles.count, mode == "approve" && operation == "CreateAgent" ? 3 : 2)
        expectNoDifference(profiles.first(where: { $0.id == peer.id })?.name,
            mode == "approve" && operation == "UpdateAgent" ? "Reviewer" : peer.name)
        expectNoDifference(profiles.first(where: { $0.id == peer.id })?.instructions, peer.instructions)
        expectNoDifference(profiles.first(where: { $0.id == owner.id })?.name,
            mode == "approve" && operation == "own-and-delegate" ? "Lead engineer" : owner.name)
        expectNoDifference(profiles.first(where: { $0.id == owner.id })?.instructions, owner.instructions)
        let memories = await saved.memories(accountID: "local", agentID: owner.id)
        expectNoDifference(memories.map(\.fact), mode == "approve" && operation == "memory" ? ["Use accessible layouts"] : [])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        expectNoDifference(model.groups.first?.memberIDs, [owner.id])
        expectNoDifference(model.agentMessages.count, mode == "approve" && operation == "own-and-delegate" ? 1 : 0)
    }

    private func projectMemoryFixture() async throws -> (URL, AppModel, UUID, AgentProfile, AgentProfile) {
        let (root, _, group, owner, peer) = try await fixture()
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        for agent in [owner, peer] {
            let change = try await agents.proposeProjectChange(accountID: "local", agentID: agent.id, action: .create,
                slug: "website", name: "Public website")
            try await agents.applyProjectChange(change, lifetime: .init())
        }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        await model.setAutoReviewEnabled(true)
        await model.setAutoReviewRules(allow: ["update_state"], ask: [])
        return (root, model, group, owner, peer)
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "archive", "save-failure"])
    func projectMemoryRequiresExplicitApprovalAndKeepsPrivateScopes(mode: String) async throws {
        let (root, model, group, owner, peer) = try await projectMemoryFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "project-fact", name: "update_state",
                argumentsJSON: Data(#"{"target":"memory","action":"write","fact":"Use accessible layouts","scope":"project","project":"website"}"#.utf8)))
            expectNoDifference(result.isError, mode != "approve"); return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: group, text: "Remember for the website project") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "project-memory", identifier: "website"))
        expectNoDifference(approval.action.context.metadata["agentMemoryScope"], "project")
        expectNoDifference(approval.action.context.metadata["agentMemoryProjectName"], "Public website")
        expectNoDifference(approval.action.context.metadata["agentMemoryProjectMembers"], "2")
        let empty = try await model.savedAgentMemories(agentID: owner.id, scope: .project); expectNoDifference(empty, [])
        if mode == "stop" { await model.stopGroup(id: group) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        let file = root.appending(path: "agents.json"), backup = root.appending(path: "backup-agents.json")
        if mode == "save-failure" {
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await model.resolveGroupApproval(approval, groupID: group, approve: mode != "deny")
        await run.value
        if mode == "save-failure" {
            try FileManager.default.removeItem(at: file); try FileManager.default.moveItem(at: backup, to: file)
        }
        let agents = try AgentService(storeURL: file)
        let saved = await agents.projectMemoriesForEditor(accountID: "local")
        expectNoDifference(saved.count, mode == "approve" ? 1 : 0)
        if mode == "approve" {
            let record = try #require(saved.first)
            expectNoDifference(record.fact, "Use accessible layouts"); expectNoDifference(record.agentID, owner.id)
            let editor = try await model.savedAgentMemories(agentID: peer.id, scope: .project)
            // Compare the complete records at the persisted date precision.
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
            expectNoDifference(try decoder.decode([AgentMemory].self, from: encoder.encode(editor)), saved)
            let privateFacts = try await model.savedAgentMemories(agentID: owner.id)
            let userFacts = try await model.savedAgentMemories(agentID: owner.id, scope: .user)
            expectNoDifference(privateFacts, []); expectNoDifference(userFacts, [])
            try await model.forgetAgentMemory(record)
            let forgotten = try await model.savedAgentMemories(agentID: peer.id, scope: .project)
            expectNoDifference(forgotten, [])
        }
        #expect(model.runningGroups.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test func mailboxProjectMemoryUsesRecipientIdentityAndHumanCanForgetArchivedAuthor() async throws {
        let (root, model, _, sender, recipient) = try await projectMemoryFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "project-fact", name: "update_state",
                argumentsJSON: Data(#"{"target":"memory","action":"write","fact":"Visual review uses amber","scope":"project","project":"website"}"#.utf8)))
            #expect(!result.isError); return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Remember for the website project"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentMemoryOwner"], recipient.name)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        let saved = try await model.savedAgentMemories(agentID: sender.id, scope: .project)
        let fact = try #require(saved.first); expectNoDifference(fact.agentID, recipient.id)
        await model.archiveAgent(id: recipient.id)
        try await model.forgetAgentMemory(fact)
        let empty = try await model.savedAgentMemories(agentID: sender.id, scope: .project); expectNoDifference(empty, [])
    }

    @Test func projectMemoryApprovalRendersInSevenLanguagesAndBothAppearances() async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        for key in ["Project memory", "Save project memory", "Forget project memory", "Forget this fact for all project members?",
                                    AgentMemoryError.projectUnavailable.rawValue, AgentMemoryError.projectDuplicate.rawValue,
                                    AgentMemoryError.projectLimit.rawValue, AgentMemoryError.invalid.rawValue, AgentMemorySearchError.invalid.rawValue] {
                            #expect(FiliconLocalization.string(key) != key)
                        }
                    }
                    for action in ["write", "forget"] {
                        let host = NSHostingView(rootView: AgentMemoryApprovalDetails(metadata: [
                            "agentMemoryScope": "project", "agentMemoryAction": action, "agentMemoryOwner": "Designer",
                            "agentMemoryProject": "website", "agentMemoryProjectName": "Public website", "agentMemoryProjectMembers": "2",
                            "agentMemoryFact": "Use accessible amber buttons and readable contrast.", "agentMemoryTier": "profile"])
                            .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                            .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        host.frame = .init(x: 0, y: 0, width: 380, height: 1_000); host.layoutSubtreeIfNeeded()
                        #expect(host.fittingSize.height <= 1_000)
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        let data = try #require(bitmap.representation(using: .png, properties: [:]))
                        if let output {
                            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                            try data.write(to: output.appending(path: "project-memory-\(action)-\(language)-\(dark ? "dark" : "light").png"))
                        }
                    }
                }
            }
        }
    }

    @Test func projectQuotaIdentityIncludesAccountAndFitsLedgerLimit() {
        let accounts = ["local", "other", "a:b", "a\u{1f}b", String(repeating: "a", count: 256)]
        let keys = accounts.map { AppModel.projectQuotaKey(accountID: $0, slug: String(repeating: "s", count: 64)) }
        expectNoDifference(Set(keys).count, accounts.count)
        #expect(keys.allSatisfy { $0.utf8.count <= 512 && !$0.contains("\u{1f}") })
        #expect(AppModel.projectQuotaKey(accountID: "a:b", slug: "c") != AppModel.projectQuotaKey(accountID: "a", slug: "b-c"))
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "archive", "save-failure"])
    func projectMembershipRequiresExplicitApproval(mode: String) async throws {
        let (root, model, groupID, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "project", name: "update_state",
                argumentsJSON: Data(#"{"target":"project","action":"create","project":"website","name":"Public website","description":"Shared description"}"#.utf8)))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        let groups = model.groups
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Create and join this collaboration project") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent-project", identifier: "website"))
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "project")
        expectNoDifference(approval.action.context.metadata["projectName"], "Public website")
        expectNoDifference(approval.action.context.metadata["projectDescription"], "Shared description")
        expectNoDifference(approval.action.context.metadata["projectCreates"], "true")
        expectNoDifference(approval.action.context.metadata["projectBeforeJoined"], "false")
        expectNoDifference(approval.action.context.metadata["projectAfterJoined"], "true")
        expectNoDifference(try storedProjects(root), [])
        var expected: [AgentProject] = []
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        let file = root.appending(path: "agents.json"), backup = root.appending(path: "agents-backup.json")
        if mode == "save-failure" {
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        if mode == "save-failure" {
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
        }
        let saved = try storedProjects(root)
        if mode == "approve" {
            let project = try #require(saved.first)
            expectNoDifference(project.memberIDs, [owner.id]); expectNoDifference(project.name, "Public website")
            expectNoDifference(project.summary, "Shared description"); expectNoDifference(saved.count, 1)
            expected = saved
            let ledger = try StorageQuotaLedger.live(dataRoot: root)
            let record = try #require(await ledger.record(scope: "workflow", key: AppModel.projectQuotaKey(accountID: "local", slug: "website")))
            #expect(record.byteCount > 0)
            expectNoDifference(record, .init(scope: "workflow", key: AppModel.projectQuotaKey(accountID: "local", slug: "website"),
                byteCount: record.byteCount, generation: 1))
            let other = await ledger.record(scope: "workflow", key: AppModel.projectQuotaKey(accountID: "other", slug: "website"))
            expectNoDifference(other, nil)
        }
        expectNoDifference(saved, expected)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        // Posting the request changes room history, not the group's members or metadata.
        expectNoDifference(model.groups.map(\.memberIDs), groups.map(\.memberIDs))
        let reopened = try AgentService(storeURL: file)
        let durable = await reopened.projects(accountID: "local")
        // The store uses millisecond timestamps; compare the full wire representation.
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970; encoder.outputFormatting = [.sortedKeys]
        expectNoDifference(try encoder.encode(durable), try encoder.encode(expected))
    }

    @Test func mailboxProjectMembershipUsesRecipientIdentity() async throws {
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "project", name: "update_state",
                argumentsJSON: Data(#"{"target":"project","action":"create","project":"design-system","name":"Design system"}"#.utf8)))
            #expect(!result.isError); return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Create the collaboration project"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentName"], recipient.name)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        let project = try #require(storedProjects(root).first)
        expectNoDifference(project.memberIDs, [recipient.id])
    }

    @Test func projectApprovalRendersInSevenLanguagesAndBothAppearances() async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        for key in ["Collaboration project membership", "Create and join project", "Join existing project", "Leave project",
                            "Project member", "Not a project member", "Project member count", AgentProjectApprovalDetails.notice,
                            AgentProjectError.invalid.rawValue, AgentProjectError.unavailable.rawValue, AgentProjectError.limit.rawValue,
                            AgentProjectError.unchanged.rawValue, AgentProjectError.stale.rawValue] {
                            #expect(FiliconLocalization.string(key) != key)
                        }
                    }
                    for mode in ["create", "join", "leave"] {
                        let metadata = ["agentName": "Designer", "projectSlug": "design-system", "projectName": "Product design system",
                            "projectDescription": "Shared project metadata for a responsive, accessible website. No private memory.",
                            "projectCreates": String(mode == "create"), "projectAction": mode,
                            "projectBeforeJoined": String(mode == "leave"), "projectAfterJoined": String(mode != "leave"),
                            "projectBeforeCount": mode == "create" ? "0" : "2",
                            "projectAfterCount": mode == "create" ? "1" : mode == "leave" ? "1" : "3"]
                        let host = NSHostingView(rootView: AgentProjectApprovalDetails(metadata: metadata)
                            .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                            .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                        host.frame = .init(x: 0, y: 0, width: 380, height: 820); host.layoutSubtreeIfNeeded()
                        #expect(host.fittingSize.height <= 820)
                        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        let data = try #require(bitmap.representation(using: .png, properties: [:]))
                        if let output {
                            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                            try data.write(to: output.appending(path: "project-\(mode)-\(language)-\(dark ? "dark" : "light").png"))
                        }
                    }
                }
            }
        }
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "stale", "archive", "save-failure"])
    func channelDisconnectRequiresExplicitApprovalAndPreservesPeers(mode: String) async throws {
        let (root, model, groupID, owner, _, own, other) = try await channelFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "channel", name: "update_state",
                argumentsJSON: Data(#"{"target":"channel","action":"disconnect","platform":"slack"}"#.utf8)))
            expectNoDifference(result.isError, mode != "approve")
            #expect(!result.wireText.contains("SECRET_MARKER") && !result.wireText.contains("PEER_CHANNEL_MARKER"))
            return "PASS"
        })
        let before = model.channelConnections
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Disconnect your Slack connection") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "channel", identifier: own.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "channel")
        expectNoDifference(approval.action.context.metadata["channelName"], own.displayName)
        expectNoDifference(approval.action.context.metadata["channelAccountLabel"], own.accountLabel)
        #expect(approval.action.risks.contains(.destructive))
        #expect(!approval.action.context.metadata.values.joined().contains("SECRET_MARKER"))
        #expect(!approval.action.context.metadata.values.joined().contains("PEER_CHANNEL_MARKER"))
        expectNoDifference(model.channelConnections, before)
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "stale" { await model.setChannelConnectionEnabled(id: own.id, enabled: false) }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        let file = root.appending(path: "channels.json"), backup = root.appending(path: "channels-backup.json")
        if mode == "save-failure" {
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        let expected = mode == "approve" ? before.filter { $0.id != own.id } : before
        expectNoDifference(model.channelConnections, expected)
        expectNoDifference(model.channelConnections.first { $0.id == other.id }, other)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        if mode == "save-failure" {
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
        }
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.channelConnections, expected)
        expectNoDifference(restored.groups.first { $0.id == groupID }?.memberIDs, [owner.id])
    }

    @Test func savedChannelRetainsItsCredentialWhenListenerCannotStart() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-start-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.channel-start.\(UUID().uuidString)")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.createChannelConnection(connectorID: "missing-connector", displayName: "Fixture", channelIDs: "C_TEST",
            token: "FAKE-CHANNEL-TOKEN", agentID: nil)
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let saved = try #require(await reopened.connections().first)
        let reference = CredentialRef(providerID: .init(rawValue: "channel.\(saved.id.uuidString.lowercased())"))
        defer { Task { try? await credentials.remove(reference) } }
        #expect(await credentials.contains(reference))
        #expect(model.channelConnections.contains { $0.id == saved.id })
        #expect(model.errorMessage != nil)
        try await credentials.remove(reference)
    }

    @Test func ambiguousChannelSaveKeepsThePersistedConnectionCredential() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-uncertain-save-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.channel-uncertain.\(UUID().uuidString)")
        let fault = ChannelStoreWriteFault(failAt: 2)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"),
            afterStoreWrite: { try fault.inject() })
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            channelService: service, credentialStoreOverride: credentials)
        await model.createChannelConnection(connectorID: "slack", displayName: "Fixture", channelIDs: "C_TEST",
            token: "FAKE-UNCERTAIN-TOKEN", agentID: nil)
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let saved = try #require(await reopened.connections().first)
        let reference = CredentialRef(providerID: .init(rawValue: "channel.\(saved.id.uuidString.lowercased())"))
        defer { Task { try? await credentials.remove(reference) } }
        #expect(await credentials.contains(reference))
        #expect(model.channelConnections.contains { $0.id == saved.id })
        try? await credentials.remove(reference)
    }

    @Test func rejectedChannelCreationCleansItsUnusedCredential() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-rejected-save-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let serviceName = "com.filicon.test.channel-rejected.\(UUID().uuidString)"
        let credentials = KeychainCredentialStore(service: serviceName)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.createChannelConnection(connectorID: "invalid connector!", displayName: "Fixture", channelIDs: "C_TEST",
            token: "FAKE-REJECTED-TOKEN", agentID: nil)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var found: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &found) == errSecItemNotFound)
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(await reopened.connections().isEmpty)
        #expect(try await reopened.pendingCredentialCleanup().isEmpty)
        #expect(model.errorMessage != nil)
    }

    @Test func channelCreationCannotPublishAcrossAccountTransition() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-account-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let serviceName = "com.filicon.test.channel-account-race.\(UUID().uuidString)"
        let credentials = KeychainCredentialStore(service: serviceName), gate = ChannelCreationWriteGate()
        defer {
            gate.release()
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName] as CFDictionary)
        }
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json"), afterStoreWrite: { gate.checkpoint() })
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, channelService: channels, credentialStoreOverride: credentials)
        let originalScope = try model.workflowExecutionScope.capture()
        let creation = Task { await model.createChannelConnection(connectorID: "slack", displayName: "Fixture", channelIDs: "C_TEST",
                                                                  token: "FAKE-ACCOUNT-TOKEN", agentID: nil) }
        let deadline = ContinuousClock.now + .seconds(5)
        while !gate.isWaiting && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gate.isWaiting, "The channel creation did not reach the checkpoint")
        let transition = Task { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        let transitionDeadline = ContinuousClock.now + .seconds(5)
        while (try? originalScope.check()) != nil && ContinuousClock.now < transitionDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require((try? originalScope.check()) == nil, "The account transition did not invalidate the original scope")
        gate.release()
        await transition.value; await creation.value
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(await reopened.connections().isEmpty)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: serviceName,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var found: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &found) == errSecItemNotFound)
    }

    @Test func channelCreationFinalCommitRejectsInvalidatedAccountScope() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-account-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", enabled: false)
        let creation = try await service.beginConnectionCreation(connection)
        let scope = AgentWorkflowExecutionScope(), accountLease = try scope.capture()
        scope.invalidate()
        await #expect(throws: CancellationError.self) {
            try await service.publishCreatedConnection(creation, commit: { operation in try accountLease.commit(operation) })
        }
        #expect(await service.connections().isEmpty)
        try await service.cancelConnectionCreation(creation)
        #expect(try await service.pendingCredentialCleanup() == [connection.secretReference])
    }

    @Test(arguments: [false, true]) func removingChannelPreservesSharedCredential(refreshAlias: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-shared-removal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.channel-shared.\(UUID().uuidString)")
        let base = "keychain://channels/fixture"
        let shared = CredentialRef(providerID: .init(rawValue: refreshAlias ? "channel.fixture.refresh" : "channel.fixture"))
        defer { Task { try? await credentials.remove(shared) } }
        try await credentials.set("FAKE-SHARED-TOKEN", for: shared)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let first = ChannelConnection(connectorID: "slack", displayName: "First", secretReference: base,
            enabled: false, authKind: refreshAlias ? .oauth : .botToken)
        let second = ChannelConnection(connectorID: "slack", displayName: "Second", secretReference: refreshAlias ? base + ".refresh" : base,
            enabled: false, authKind: .botToken)
        try await service.saveConnection(first); try await service.saveConnection(second)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.reloadWorkspaceData()
        await model.removeChannelConnection(id: first.id)
        #expect(await credentials.contains(shared))
        #expect(model.channelConnections.map(\.id) == [second.id])
        await model.removeChannelConnection(id: second.id)
        #expect(!(await credentials.contains(shared)))
        try? await credentials.remove(shared)
    }

    @Test func pendingChannelCredentialCleanupResumesAfterRestart() async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-cleanup-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = KeychainCredentialStore(service: "com.filicon.test.channel-cleanup.\(UUID().uuidString)")
        let reference = CredentialRef(providerID: .init(rawValue: "channel.fixture"))
        defer { Task { try? await credentials.remove(reference) } }
        try await credentials.set("FAKE-RESTART-TOKEN", for: reference)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", enabled: false)
        try await service.saveConnection(connection)
        try await service.removeConnectionAndRetireCredentials(id: connection.id)
        #expect(await credentials.contains(reference))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.reloadWorkspaceData()
        #expect(!(await credentials.contains(reference)))
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(try await reopened.pendingCredentialCleanup().isEmpty)
        await #expect(throws: ChannelServiceError.invalidConnection) { try await reopened.saveConnection(connection) }
    }

    @Test(arguments: [false, true]) func abandonedChannelCreationCleansItsCredentialAfterRestart(oauth: Bool) async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-create-crash-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let credentials = KeychainCredentialStore(service: "com.filicon.test.channel-create-crash.\(UUID().uuidString)")
        let reference = CredentialRef(providerID: .init(rawValue: "channel.fixture"))
        let refresh = CredentialRef(providerID: .init(rawValue: "channel.fixture.refresh"))
        defer { Task { try? await credentials.remove(reference); try? await credentials.remove(refresh) } }
        try await credentials.set("FAKE-ABANDONED-TOKEN", for: reference)
        if oauth { try await credentials.set("FAKE-ABANDONED-REFRESH", for: refresh) }
        let owner = UUID()
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/fixture", enabled: false, authKind: oauth ? .oauth : .botToken)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(connection))
        let state: [String: Any] = ["schemaVersion": 1, "connections": [], "inbound": [], "deliveries": [], "failureWakes": [],
            "pendingConnectionCreations": [owner.uuidString: ["ownerID": owner.uuidString, "connection": encoded]]]
        try JSONSerialization.data(withJSONObject: state).write(to: root.appending(path: "channels.json"))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, credentialStoreOverride: credentials)
        await model.reloadWorkspaceData()
        #expect(!(await credentials.contains(reference)))
        #expect(!(await credentials.contains(refresh)))
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(await reopened.connections().isEmpty)
        #expect(try await reopened.pendingCredentialCleanup().isEmpty)
        await #expect(throws: ChannelServiceError.invalidConnection) { try await reopened.saveConnection(connection) }
        try? await credentials.remove(reference)
        try? await credentials.remove(refresh)
    }

    @Test func externalChannelChangeInvalidatesPendingDisconnectAndRefreshesView() async throws {
        let (root, model, groupID, _, _, own, peer) = try await channelFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "channel", name: "update_state",
                argumentsJSON: Data(#"{"target":"channel","action":"disconnect","platform":"slack"}"#.utf8)))
            #expect(result.isError)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Disconnect your Slack connection") }
        let approval = try await pending(model, tool: "update_state")
        let external = try ChannelService(storeURL: root.appending(path: "channels.json"))
        var changed = peer; changed.displayName = "Updated by another instance"
        try await external.saveConnection(changed)
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        await run.value
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connections = await reopened.connections()
        #expect(connections.contains { $0.id == own.id })
        #expect(connections.first { $0.id == peer.id }?.displayName == changed.displayName)
        #expect(model.channelConnections.first { $0.id == peer.id }?.displayName == changed.displayName)
    }

    @Test func mailboxDisconnectTargetsRecipientNotSender() async throws {
        let (root, model, _, sender, recipient, own, other) = try await channelFixture(mailbox: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "channel", name: "update_state",
                argumentsJSON: Data(#"{"target":"channel","action":"disconnect","platform":"slack"}"#.utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Disconnect your Slack connection"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "channel", identifier: own.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentName"], recipient.name)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        expectNoDifference(model.channelConnections, [other])
    }

    @Test func channelApprovalRendersInSevenLanguagesAndBothAppearances() async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        for key in ["Disconnect agent channel", "Connection enabled", "Connection disabled",
                                    ChannelDisconnectionError.invalid.rawValue, ChannelDisconnectionError.unavailable.rawValue,
                                    ChannelDisconnectionError.ambiguous.rawValue, ChannelDisconnectionError.stale.rawValue] {
                            #expect(FiliconLocalization.string(key) != key)
                        }
                    }
                    let metadata = ["agentName": "Designer", "channelName": "Product workspace", "channelPlatform": "slack",
                        "channelAccountLabel": "C0123456789, C9876543210", "channelID": "00000000-0000-0000-0000-000000000001",
                        "channelEnabled": "true", "channelInboundCount": "10000", "channelDeliveryCount": "1500",
                        "channelPendingCount": "500", "channelFailureCount": "20"]
                    let host = NSHostingView(rootView: AgentChannelDisconnectionDetails(metadata: metadata)
                        .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 380, height: 800)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 800)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try data.write(to: output.appending(path: "channel-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    @Test(arguments: ["approve", "hidden-only", "deny", "stop", "account", "delete", "duplicate", "archive", "disk", "manual"], [false, true])
    func sidebarSettingsUseOneApprovalAndRespectBinding(mode: String, hidden: Bool) async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        await model.registry.register(ManagingAgentProvider { request, execute in
            let instructions = request.messages.filter { $0.role == .system }.map(\.text).joined()
            #expect(instructions.contains("hidden_from_sidebar"))
            let notification = mode == "hidden-only" ? "" : "\"notify_on_updates\":false,"
            let result = try await execute(.init(id: "sidebar-settings", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\(notification)\"hidden_from_sidebar\":\(hidden)}".utf8)))
            expectNoDifference(result.isError, mode != "approve" && mode != "hidden-only")
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change your sidebar visibility and notification preference") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], chatID.uuidString)
        expectNoDifference(model.hiddenConversations.contains(where: { $0.id == chatID }), !hidden)
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, true)
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "delete" { model.deleteConversation(id: chatID) }
        if mode == "duplicate" { #expect(await model.addConversation(agentID: owner.id) != nil) }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        if mode == "manual" { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: !hidden)) }
        if mode == "disk" {
            let file = root.appending(path: "agents.json")
            try FileManager.default.moveItem(at: file, to: root.appending(path: "agents-backup.json"))
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, mode != "approve")
        expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        expectNoDifference(model.groups.first { $0.id == groupID }?.memberIDs, [owner.id])
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        if mode == "approve" || mode == "hidden-only" {
            expectNoDifference(model.hiddenConversations.contains(where: { $0.id == chatID }), hidden)
            let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
            await reopened.bootstrap()
            expectNoDifference(reopened.hiddenConversations.contains(where: { $0.id == chatID }), hidden)
            expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, mode == "hidden-only")
        }
    }

    @Test(arguments: [false, true])
    func sidebarSettingsRejectMissingOrAmbiguousHistory(duplicate: Bool) async throws {
        let (root, model, groupID, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        if duplicate {
            #expect(await model.addConversation(agentID: owner.id) != nil)
            #expect(await model.addConversation(agentID: owner.id) != nil)
        }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "no-target", name: "update_state",
                argumentsJSON: Data(#"{"target":"settings","action":"set","hidden_from_sidebar":true}"#.utf8)))
            #expect(result.isError)
            return "PASS"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Hide your chat")
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        #expect(model.agentSidebarVisibility.isEmpty)
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "aba", "archive"], [false, true])
    func ownNotificationSettingsAlwaysAskAndRespectLifecycle(mode: String, enabled: Bool) async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var initial = owner; initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        await model.registry.register(ManagingAgentProvider { request, execute in
            let instructions = request.messages.filter { $0.role == .system }.map(\.text).joined()
            #expect(instructions.contains("Own notify_on_updates: \(!enabled)"))
            let result = try await execute(.init(id: "settings", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change your update notification preference") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: owner.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "settings")
        expectNoDifference(approval.action.context.metadata["previousAgentNotifyOnUpdates"], String(!enabled))
        expectNoDifference(approval.action.context.metadata["agentNotifyOnUpdates"], String(enabled))
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !enabled)
        #expect(!approval.action.context.metadata.values.joined().contains("PRIVATE"))
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        if mode == "aba" {
            for value in [enabled, !enabled] {
                var changed = try #require(model.agents.first { $0.id == owner.id })
                changed.notifyOnAgentUpdates = value
                #expect(await model.updateAgent(changed))
            }
        }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        let expected = mode == "approve" ? enabled : !enabled
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, expected)
        expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        expectNoDifference(model.groups.first { $0.id == groupID }?.memberIDs, [owner.id])
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, expected)
        let projected = AgentNotificationProjection.notificationSnapshots(profiles: restored.agents, tasks: [])
        expectNoDifference(projected.first { $0.id == owner.id.uuidString.lowercased() }?.notifyEnabled, expected)
    }

    @Test func mailboxSettingsBelongToRecipientAndManualEditsPersist() async throws {
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "settings", name: "update_state",
                argumentsJSON: Data(#"{"target":"settings","action":"set","notify_on_updates":false}"#.utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Mute your own update alerts"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: recipient.id.uuidString))
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        expectNoDifference(model.agents.first { $0.id == sender.id }?.notifyOnAgentUpdates, true)
        let muted = try #require(model.agents.first { $0.id == recipient.id })
        expectNoDifference(muted.notifyOnAgentUpdates, false)
        #expect(await model.updateAgent(recipient) == false)
        var fresh = muted; fresh.notifyOnAgentUpdates = true
        #expect(await model.updateAgent(fresh))
        let newAgent = try #require(await model.createAgent(name: "Quiet", summary: "", instructions: "",
            providerID: "management-fixture", modelID: "test", notifyOnAgentUpdates: false))
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.agents.first { $0.id == recipient.id }?.notifyOnAgentUpdates, true)
        expectNoDifference(restored.agents.first { $0.id == newAgent.id }?.notifyOnAgentUpdates, false)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func notificationApprovalRendersInSevenLanguagesAndBothAppearances(language: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for enabled in [false, true] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" { #expect(FiliconLocalization.string("Agent update notifications") != "Agent update notifications") }
                    let metadata = ["agentName": "Designer", "previousAgentNotifyOnUpdates": String(!enabled), "agentNotifyOnUpdates": String(enabled)]
                    let host = NSHostingView(rootView: AgentSettingsApprovalDetails(metadata: metadata)
                        .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 380, height: 440)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 440)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try data.write(to: output.appending(path: "settings-\(enabled)-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func sidebarApprovalRendersBothChanges(language: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        let owner = AgentProfile(name: "Designer")
        let chatID = UUID(uuidString: "00000000-0000-0000-0000-000000000031")!
        for hidden in [false, true] {
            let visibility = AgentSidebarVisibility(accountID: "PRIVATE_ACCOUNT", agentID: owner.id,
                conversationID: chatID, hidden: hidden)
            let change = AgentSettingsChange(agentID: owner.id, notifyOnUpdates: false, previousValue: true,
                previousRevision: nil, visibility: .init(proposed: visibility, previous: nil, previousHidden: !hidden))
            let metadata = AgentSettingsApprovalPresentation.metadata(sender: owner, change: change,
                conversationTitle: "Design review — accessibility and navigation")
            expectNoDifference(metadata["previousAgentHiddenFromSidebar"], String(!hidden))
            expectNoDifference(metadata["agentHiddenFromSidebar"], String(hidden))
            expectNoDifference(metadata["agentSidebarConversationID"], chatID.uuidString)
            expectNoDifference(metadata["previousAgentNotifyOnUpdates"], "true")
            expectNoDifference(metadata["agentNotifyOnUpdates"], "false")
            #expect(!metadata.values.joined().contains("PRIVATE_ACCOUNT"))
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    for key in ["Agent settings", "Sidebar visibility", "Visible in sidebar", "Hidden from sidebar", "Chat ID"] {
                        if language != "en" { #expect(FiliconLocalization.string(key) != key) }
                    }
                    let host = NSHostingView(rootView: AgentSettingsApprovalDetails(metadata: metadata)
                        .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 380, height: 760)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 760)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try data.write(to: output.appending(path: "sidebar-\(hidden)-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    private func persistedRoutine(_ value: Automation?) throws -> Automation? {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(Automation?.self, from: encoder.encode(value))
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "stale"], ["pause", "resume", "delete"])
    func ownRoutineUsesExplicitApprovalAndLifecycleFences(mode: String, action: String) async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = String(repeating: "Review accessible layout; do not publish. ", count: 100) + "END_OF_FULL_TASK"
        await model.createAutomation(agentID: owner.id, name: "Design check", prompt: prompt, schedule: "@every 1h")
        await model.createAutomation(agentID: peer.id, name: "PRIVATE_PEER_ROUTINE", prompt: "PRIVATE_PEER_TASK", schedule: "@daily")
        let id = try #require(model.automations.first { $0.agentID == owner.id }?.id)
        if action == "resume" { await model.setAutomationEnabled(id: id, enabled: false) }
        let before = try #require(model.automations.first { $0.id == id })
        let other = try #require(model.automations.first { $0.agentID == peer.id })
        await model.registry.register(ManagingAgentProvider { request, execute in
            let system = request.messages.filter { $0.role == .system }.map(\.text).joined()
            #expect(system.contains(id.uuidString) && !system.contains(other.id.uuidString) && !system.contains("PRIVATE_PEER_"))
            let result = try await execute(.init(id: "routine", name: "update_state",
                argumentsJSON: JSONEncoder().encode(["target": "routine", "action": action, "id": id.uuidString])))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "\(action) your routine") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "automation", identifier: id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "routine")
        expectNoDifference(approval.action.context.metadata["agentRoutineAction"], action)
        expectNoDifference(approval.action.context.metadata["agentRoutineID"], id.uuidString)
        expectNoDifference(approval.action.risks.contains(.destructive), action == "delete")
        expectNoDifference(approval.action.context.metadata["agentRoutinePrompt"], prompt)
        expectNoDifference(approval.action.context.metadata["agentRoutineTrigger"], try AutomationStateChange(operation: .pause, automation: before).triggerJSON)
        expectNoDifference(approval.action.context.metadata["agentName"], owner.name)
        #expect(!approval.action.context.metadata.values.joined().contains("PRIVATE_"))
        expectNoDifference(model.automations.first { $0.id == id }, before)
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "stale" { await model.setAutomationEnabled(id: id, enabled: before.enabled) }
        if action == "delete" && mode == "approve" {
            await expectDifference(model.automations) {
                await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
                await run.value
            } changes: {
                $0.removeAll { $0.id == id }
            }
        } else {
            await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        }
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        let saved = model.automations.first { $0.id == id }
        if action == "delete" && mode == "approve" { #expect(saved == nil) }
        else {
            let saved = try #require(saved)
            expectNoDifference(saved.enabled, mode == "approve" ? !before.enabled : before.enabled)
            expectNoDifference(saved.name, before.name); expectNoDifference(saved.prompt, before.prompt)
            expectNoDifference(saved.trigger, before.trigger)
            expectNoDifference(saved.revision, before.revision + ((mode == "approve" || mode == "stale") ? 1 : 0))
        }
        expectNoDifference(model.automations.first { $0.id == other.id }, other)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.agentMessages.isEmpty)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.automations.first { $0.id == id }, try persistedRoutine(saved))
        expectNoDifference(restored.automationHistory[id] ?? [], [])
    }

    @Test(arguments: ["pause", "delete"]) func mailboxRoutineBelongsToRecipientOnly(action: String) async throws {
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for owner in [sender, recipient] {
            await model.createAutomation(agentID: owner.id, name: owner.name + " task", prompt: "Review", schedule: "@daily")
        }
        let own = try #require(model.automations.first { $0.agentID == recipient.id })
        let other = try #require(model.automations.first { $0.agentID == sender.id })
        await model.registry.register(ManagingAgentProvider { _, execute in
            await #expect(throws: AutomationStateChangeError.unavailable) {
                _ = try await execute(.init(id: "other", name: "update_state",
                    argumentsJSON: JSONEncoder().encode(["target": "routine", "action": action, "id": other.id.uuidString])))
            }
            let result = try await execute(.init(id: "own", name: "update_state",
                argumentsJSON: JSONEncoder().encode(["target": "routine", "action": action, "id": own.id.uuidString])))
            #expect(!result.isError)
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "\(action) your own routine"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "automation", identifier: own.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentName"], recipient.name)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        expectNoDifference(model.automations.first { $0.id == own.id }?.enabled, action == "delete" ? nil : false)
        expectNoDifference(model.automations.first { $0.id == other.id }, other)
        expectNoDifference(model.agentMessages.first?.delivery?.state, .completed)
    }

    @Test(arguments: ["approve", "deny", "stop", "account"], ["create", "update", "create-github", "update-github", "create-slack", "update-slack", "create-group", "update-group", "create-mixed", "update-mixed", "create-linear", "update-linear", "create-cycle", "update-cycle", "create-sentry", "update-sentry", "create-pagerduty", "update-pagerduty", "create-teams", "update-teams"])
    func routineWritesShowCompleteReviewAndRespectLifecycle(mode: String, scenario: String) async throws {
        let action = scenario.hasPrefix("create") ? "create" : "update"
        let github = scenario.hasSuffix("github"), slack = scenario.hasSuffix("slack"), linear = scenario.hasSuffix("linear"), cycle = scenario.hasSuffix("cycle"), sentry = scenario.hasSuffix("sentry"), pagerDuty = scenario.hasSuffix("pagerduty"), teams = scenario.hasSuffix("teams")
        let mixed = scenario.hasSuffix("mixed")
        let group = scenario.hasSuffix("group") || mixed
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setTimeZone("Asia/Taipei")
        let previousPrompt = String(repeating: "Review previous layout. ", count: 100) + "OLD_TASK_END"
        let proposedPrompt = String(repeating: "Review contrast; do not publish. ", count: 100) + "NEW_TASK_END"
        await model.createAutomation(agentID: owner.id, name: "Original", prompt: previousPrompt, schedule: "@every 1h")
        await model.createAutomation(agentID: peer.id, name: "PRIVATE_PEER_ROUTINE", prompt: "PRIVATE_PEER_TASK", schedule: "@daily")
        let before = model.automations
        let own = try #require(before.first { $0.agentID == owner.id })
        let other = try #require(before.first { $0.agentID == peer.id })
        var fields: [String: Any] = ["target": "routine", "action": action, "name": "Approved review",
                                    "prompt": proposedPrompt, "schedule": "@every 2h"]
        if action == "update" { fields["id"] = own.id.uuidString; fields["enabled"] = false }
        if github {
            fields.removeValue(forKey: "schedule")
            fields["trigger"] = ["type": "github", "repo": "example/project", "events": ["review-approved", "ci-failed"],
                "ciBranch": "main", "userAllowlist": ["author", "reviewer"]]
        }
        if slack {
            fields.removeValue(forKey: "schedule")
            fields["trigger"] = ["type": "slack", "channel": "*", "match": ["kind": "reaction", "emoji": ["eyes"]]]
        }
        if linear { fields.removeValue(forKey: "schedule"); fields["trigger"] = linearRoutineFields }
        if cycle { fields.removeValue(forKey: "schedule"); fields["trigger"] = cycleRoutineFields }
        if sentry { fields.removeValue(forKey: "schedule"); fields["trigger"] = sentryRoutineFields }
        if pagerDuty { fields.removeValue(forKey: "schedule"); fields["trigger"] = pagerDutyRoutineFields }
        if teams { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "microsoftTeams", "tenantId": "aaaaaaaa-0000-0000-0000-000000000001", "teamId": "19:team@thread.tacv2", "messageContains": "deploy"] }
        if group { fields.removeValue(forKey: "schedule"); fields["trigger"] = mixed ? mixedGroupFields : eventGroupFields }
        let arguments = try JSONSerialization.data(withJSONObject: fields)
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "routine-write", name: "update_state", argumentsJSON: arguments))
            #expect(!result.isError)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "\(action) your own routine") }
        let approval = try await pending(model, tool: "update_state")
        let metadata = approval.action.context.metadata
        let id = try #require(metadata["agentRoutineID"].flatMap(UUID.init(uuidString:)))
        expectNoDifference(approval.action.target, .resource(kind: "automation", identifier: id.uuidString))
        expectNoDifference(metadata["agentRoutineAction"], action)
        expectNoDifference(metadata["agentName"], owner.name)
        expectNoDifference(metadata["agentRoutineName"], "Approved review")
        expectNoDifference(metadata["agentRoutinePrompt"], proposedPrompt)
        expectNoDifference(metadata["agentRoutineEnabled"], action == "create" ? "true" : "false")
        expectNoDifference(metadata["agentRoutineGitHubTrigger"], github || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineSlackTrigger"], slack || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineLinearTrigger"], linear || cycle || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineSentryTrigger"], sentry || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutinePagerDutyTrigger"], pagerDuty || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineTeamsTrigger"], teams ? "true" : nil)
        expectNoDifference(metadata["agentRoutineAnyOfTrigger"], group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineTimeGroupTrigger"], mixed ? "true" : nil)
        let trigger: AutomationTrigger = teams ? try teamsRoutineTrigger() : cycle ? try cycleRoutineTrigger() : pagerDuty ? try pagerDutyRoutineTrigger() : sentry ? try sentryRoutineTrigger() : linear ? try linearRoutineTrigger() : group ? try (mixed ? mixedGroupTrigger() : eventGroupTrigger()) : github ? .platform(.github(try .init(repo: "example/project", events: ["review-approved", "ci-failed"],
            ciBranch: "main", userAllowlist: ["author", "reviewer"]))) : slack ? .platform(.slack(try .init(channel: "*", match: .reaction(emoji: ["eyes"], bySelf: false)))) : .cron(expression: "@every 2h", timeZoneIdentifier: "Asia/Taipei")
        let proposed = Automation(id: id, agentID: owner.id, name: "Approved review", prompt: proposedPrompt, trigger: trigger)
        expectNoDifference(metadata["agentRoutineTrigger"], try AutomationStateChange(operation: .create, automation: proposed).triggerJSON)
        if action == "update" {
            expectNoDifference(id, own.id)
            expectNoDifference(metadata["previousAgentRoutineName"], own.name)
            expectNoDifference(metadata["previousAgentRoutinePrompt"], previousPrompt)
            expectNoDifference(metadata["previousAgentRoutineEnabled"], "true")
            expectNoDifference(metadata["previousAgentRoutineTrigger"], try AutomationStateChange(operation: .pause, automation: own).triggerJSON)
        } else {
            #expect(id != own.id && id != other.id)
            #expect(metadata.keys.allSatisfy { !$0.hasPrefix("previousAgentRoutine") })
        }
        #expect(!metadata.values.joined().contains("PRIVATE_"))
        expectNoDifference(model.automations, before)
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        if mode == "approve" {
            let saved = try #require(model.automations.first { $0.id == id })
            expectNoDifference(saved.agentID, owner.id)
            expectNoDifference(saved.name, "Approved review"); expectNoDifference(saved.prompt, proposedPrompt)
            expectNoDifference(saved.trigger, trigger); expectNoDifference(saved.enabled, action == "create")
            expectNoDifference(saved.revision, action == "create" ? 1 : own.revision + 1)
            expectNoDifference(saved.lastRunAt, nil)
            if action == "create" && ((!github && !slack && !linear && !cycle && !sentry && !pagerDuty && !teams && !group) || mixed) { #expect(try #require(saved.nextRunAt) > saved.createdAt) }
            else { expectNoDifference(saved.nextRunAt, nil) }
            if action == "update" { expectNoDifference(saved.createdAt, own.createdAt) }
            expectNoDifference(model.automations.count, before.count + (action == "create" ? 1 : 0))
        } else { expectNoDifference(model.automations, before) }
        expectNoDifference(model.automations.first { $0.id == other.id }, other)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.agentMessages.isEmpty)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.automations.first { $0.id == id }, try persistedRoutine(model.automations.first { $0.id == id }))
        expectNoDifference(restored.automationHistory[id] ?? [], [])
    }

    @Test(arguments: ["create", "update", "create-github", "update-github", "create-slack", "update-slack", "create-group", "update-group", "create-mixed", "update-mixed", "create-linear", "update-linear", "create-cycle", "update-cycle", "create-sentry", "update-sentry", "create-pagerduty", "update-pagerduty", "create-teams", "update-teams"]) func mailboxRoutineWritesAreBoundToRecipient(scenario: String) async throws {
        let action = scenario.hasPrefix("create") ? "create" : "update"
        let github = scenario.hasSuffix("github"), slack = scenario.hasSuffix("slack"), linear = scenario.hasSuffix("linear"), cycle = scenario.hasSuffix("cycle"), sentry = scenario.hasSuffix("sentry"), pagerDuty = scenario.hasSuffix("pagerduty"), teams = scenario.hasSuffix("teams")
        let mixed = scenario.hasSuffix("mixed")
        let group = scenario.hasSuffix("group") || mixed, groupJSON = try JSONSerialization.data(withJSONObject: mixed ? mixedGroupFields : eventGroupFields)
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setTimeZone("Asia/Taipei")
        for owner in [sender, recipient] {
            await model.createAutomation(agentID: owner.id, name: owner.name, prompt: "Original", schedule: "@daily")
        }
        let own = try #require(model.automations.first { $0.agentID == recipient.id })
        let other = try #require(model.automations.first { $0.agentID == sender.id })
        await model.registry.register(ManagingAgentProvider { _, execute in
            await #expect(throws: AutomationStateChangeError.unavailable) {
                _ = try await execute(.init(id: "foreign", name: "update_state", argumentsJSON: JSONEncoder().encode([
                    "target": "routine", "action": "update", "id": other.id.uuidString, "prompt": "Do not write"])))
            }
            var fields: [String: Any] = ["target": "routine", "action": action, "prompt": "Recipient's new task"]
            if action == "create" { fields["name"] = "Recipient review"; fields["schedule"] = "@daily" }
            else { fields["id"] = own.id.uuidString }
            if github {
                fields.removeValue(forKey: "schedule")
                fields["trigger"] = ["type": "github", "repo": "example/project", "events": ["pr-opened"]]
            }
            if slack {
                fields.removeValue(forKey: "schedule")
                fields["trigger"] = ["type": "slack", "channel": "C123", "match": ["kind": "keyword", "keyword": "design"]]
            }
            if linear { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "linear", "event": ["case": "issueCreated"]] }
            if cycle { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "linear", "event": ["case": "endOfCycle"]] }
            if sentry { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "sentry", "event": ["case": "issueAny"]] }
            if pagerDuty { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "pagerduty", "event": ["case": "incidentAny"]] }
            if teams { fields.removeValue(forKey: "schedule"); fields["trigger"] = ["type": "microsoftTeams", "tenantId": "aaaaaaaa-0000-0000-0000-000000000001", "teamId": "19:team@thread.tacv2", "messageContains": "deploy"] }
            if group { fields.removeValue(forKey: "schedule"); fields["trigger"] = try JSONSerialization.jsonObject(with: groupJSON) }
            _ = try await execute(.init(id: "own", name: "update_state", argumentsJSON: JSONSerialization.data(withJSONObject: fields)))
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "\(action) your routine"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentName"], recipient.name)
        let id = try #require(approval.action.context.metadata["agentRoutineID"].flatMap(UUID.init(uuidString:)))
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        let saved = try #require(model.automations.first { $0.id == id })
        expectNoDifference(saved.agentID, recipient.id); expectNoDifference(saved.prompt, "Recipient's new task")
        if group { expectNoDifference(saved.trigger, try (mixed ? mixedGroupTrigger() : eventGroupTrigger())) }
        if linear { expectNoDifference(saved.trigger, .platform(.linear(try .init(event: "issueCreated", allowedEvents: ["issueCreated"])))) }
        if cycle { expectNoDifference(saved.trigger, .platform(.linear(try .init(event: "endOfCycle", allowedEvents: ["endOfCycle"])))) }
        if sentry { expectNoDifference(saved.trigger, .platform(.sentry(try .init(event: "issueAny", allowedEvents: ["issueAny"])))) }
        if pagerDuty { expectNoDifference(saved.trigger, .platform(.pagerDuty(try .init(event: "incidentAny", allowedEvents: ["incidentAny"])))) }
        if teams { expectNoDifference(saved.trigger, try teamsRoutineTrigger()) }
        expectNoDifference(model.automations.first { $0.id == other.id }, other)
        expectNoDifference(model.agentMessages.first?.delivery?.state, .completed)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"],
          ["pause", "resume", "delete", "create", "update", "create-github", "update-github", "create-slack", "update-slack", "create-group", "update-group", "create-mixed", "update-mixed", "create-linear", "update-linear", "create-cycle", "update-cycle", "create-sentry", "update-sentry", "create-pagerduty", "update-pagerduty", "create-teams", "update-teams"])
    func routinePreviewRendersInSevenLanguages(language: String, scenario: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        let github = scenario.hasSuffix("github"), slack = scenario.hasSuffix("slack"), linear = scenario.hasSuffix("linear"), cycle = scenario.hasSuffix("cycle"), sentry = scenario.hasSuffix("sentry"), pagerDuty = scenario.hasSuffix("pagerduty"), teams = scenario.hasSuffix("teams")
        let mixed = scenario.hasSuffix("mixed")
        let group = scenario.hasSuffix("group") || mixed
        let action = scenario.replacingOccurrences(of: "-github", with: "").replacingOccurrences(of: "-slack", with: "").replacingOccurrences(of: "-group", with: "").replacingOccurrences(of: "-mixed", with: "").replacingOccurrences(of: "-linear", with: "").replacingOccurrences(of: "-cycle", with: "").replacingOccurrences(of: "-sentry", with: "").replacingOccurrences(of: "-pagerduty", with: "").replacingOccurrences(of: "-teams", with: "")
        try await withUIRenderTurn(language: language) {
            let titles = ["pause": "Pause own routine", "resume": "Resume own routine", "delete": "Delete own routine",
                          "create": "Create own routine", "update": "Update own routine"]
            let title = try #require(titles[action])
            if language != "en" { #expect(FiliconLocalization.string(title) != title) }
            var metadata = ["agentName": "Designer", "agentRoutineAction": action, "agentRoutineName": "Daily design review",
                            "agentRoutineEnabled": "true",
                            "agentRoutineID": "00000000-0000-0000-0000-000000000010",
                            "agentRoutinePrompt": "Review accessible contrast. Do not publish.",
                            "agentRoutineTrigger": "{\n  cron: {\n    expression: 0 9 * * *,\n    timeZoneIdentifier: Asia/Taipei\n  }\n}"]
            if action == "update" {
                metadata["previousAgentRoutineName"] = "Weekly design review"
                metadata["previousAgentRoutineEnabled"] = "false"
                metadata["previousAgentRoutinePrompt"] = "Review previous layout. Do not publish."
                metadata["previousAgentRoutineTrigger"] = "{\n  cron: {\n    expression: @weekly,\n    timeZoneIdentifier: Asia/Taipei\n  }\n}"
            }
            if github {
                metadata["agentRoutineGitHubTrigger"] = "true"
                let trigger = AutomationTrigger.platform(.github(try .init(repo: "example/project", events: ["review-approved", "ci-failed"],
                    ciBranch: "main", userAllowlist: ["author", "reviewer"])))
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: trigger)).triggerJSON
            }
            if slack {
                metadata["agentRoutineSlackTrigger"] = "true"
                let trigger = AutomationTrigger.platform(.slack(try .init(channel: "*", match: .reaction(emoji: ["eyes", "thumbsup"], bySelf: false))))
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: trigger)).triggerJSON
            }
            if linear || cycle || group {
                metadata["agentRoutineLinearTrigger"] = "true"
                let disclosure = "Linear requires existing authenticated ingress; no webhook or connection is installed or started. Supports issue creation, actual status changes and cycle completion. Completion requires completedAt changing from null to a valid time, including early completion; a scheduled end date alone does not trigger it. Filters use exact UUIDs, not names; empty means any. statusIds is only for statusChanged; cycleIds is only for endOfCycle. Cycles have no project relationship, so projectIds must be omitted or empty. Replay protection is bounded. Queued events may trigger after approval and incur model costs."
                if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: cycle ? cycleRoutineTrigger() : linearRoutineTrigger())).triggerJSON
            }
            if sentry || group {
                metadata["agentRoutineSentryTrigger"] = "true"
                let disclosure = "Sentry requires existing authenticated ingress; no webhook or connection is installed or started. Supports issue creation, resolution, assignment, archiving and reopening; issueAny matches these five cases, not all events. Project filters use exact decimal IDs, not names; empty means any project. Replay protection is bounded and signatures do not prove freshness. Queued events may trigger after approval and incur model costs."
                if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: sentryRoutineTrigger())).triggerJSON
            }
            if teams {
                metadata["agentRoutineTeamsTrigger"] = "true"
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: teamsRoutineTrigger())).triggerJSON
            }
            if pagerDuty || group {
                metadata["agentRoutinePagerDutyTrigger"] = "true"
                let disclosure = "PagerDuty requires existing authenticated ingress; no webhook or connection is installed or started. Supports incident triggering, acknowledgment, resolution and escalation; incidentAny matches these four cases only. Service filters use exact case-sensitive IDs with no name lookup; empty means any service. Replay protection is bounded; occurred_at is event time, not delivery freshness. Queued events may trigger after approval and incur model costs."
                if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: pagerDutyRoutineTrigger())).triggerJSON
            }
            if group {
                metadata["agentRoutineGitHubTrigger"] = "true"
                metadata["agentRoutineSlackTrigger"] = "true"
                metadata["agentRoutineAnyOfTrigger"] = "true"
                if mixed {
                    metadata["agentRoutineTimeGroupTrigger"] = "true"
                    let disclosure = "Time conditions use the earliest next run; simultaneous time matches run once without catch-up. Event and manual runs also reset interval timers. Each approved time zone stays fixed. More conditions may cause more runs and model costs."
                    if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
                }
                metadata["agentRoutineTrigger"] = try AutomationStateChange(operation: .create, automation: .init(agentID: UUID(),
                    name: "Review", prompt: "Review contrast", trigger: mixed ? mixedGroupTrigger() : eventGroupTrigger())).triggerJSON
                let disclosure = "Any one condition can trigger this same task (OR, not AND). A delivery matching several conditions is included once. Different deliveries may cause additional runs and model costs. Each condition keeps its own filters; no new connections or permissions are granted."
                if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
            }
            let host = NSHostingView(rootView: AgentRoutineApprovalDetails(metadata: metadata)
                .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
            host.appearance = NSAppearance(named: .aqua)
            let height: CGFloat = (action == "update" ? 830 : 570) + (mixed ? 5_000 : group ? 4_500 : linear || cycle || sentry || pagerDuty || teams ? 1_100 : github || slack ? 600 : 0)
            host.frame = .init(x: 0, y: 0, width: 380, height: height)
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height <= height)
            host.frame.size.height = host.fittingSize.height
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output {
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "routine-\(scenario)-\(language).png"))
            }
        }
    }

    @Test func teamsApprovalDisclosureRendersInSevenLanguagesAndBothAppearances() async throws {
        let enabledLabels = ["en": "Enabled", "zh-Hant": "已啟用", "zh-Hans": "已启用", "fr": "Activé", "es": "Activado", "ja": "有効", "ko": "활성화됨"]
        let disclosure = "Approval saves a Teams definition. Restricted events require an existing signed Teams route and a Microsoft account linked to the current Filicon account; regex remains off. Use exact IDs and literal text; empty channel IDs allow any channel in the selected teams. Other OR conditions and explicit Run Now may still run and incur model costs. Approval grants no connection, login or tool permissions."
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        let trigger = try teamsRoutineTrigger()
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        #expect(FiliconLocalization.string(disclosure) != disclosure)
                        #expect(FiliconLocalization.string(AutomationStateChangeError.invalidTeamsTrigger.rawValue) != AutomationStateChangeError.invalidTeamsTrigger.rawValue)
                    }
                    expectNoDifference(FiliconLocalization.string("Enabled"), enabledLabels[language])
                    let routine = Automation(agentID: UUID(), name: "Teams review", prompt: "Review only; do not publish.",
                        trigger: .anyOf([.cron(expression: "@daily", timeZoneIdentifier: "Asia/Taipei"), trigger]))
                    let metadata = ["agentName": "Designer", "agentRoutineAction": "update", "agentRoutineName": routine.name,
                        "agentRoutineID": routine.id.uuidString, "agentRoutinePrompt": routine.prompt, "agentRoutineEnabled": "true",
                        "agentRoutineTrigger": try AutomationStateChange(operation: .create, automation: routine).triggerJSON,
                        "previousAgentRoutineName": "Daily review", "previousAgentRoutinePrompt": "Review only",
                        "previousAgentRoutineTrigger": "@daily · Asia/Taipei", "previousAgentRoutineEnabled": "false",
                        "agentRoutineTeamsTrigger": "true", "agentRoutineAnyOfTrigger": "true", "agentRoutineTimeGroupTrigger": "true"]
                    let host = NSHostingView(rootView: AgentRoutineApprovalDetails(metadata: metadata)
                        .padding(20).frame(width: 440).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 440, height: 3_000)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height < 3_000 && host.fittingSize.height > 600)
                    host.frame.size.height = host.fittingSize.height
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:]))
                            .write(to: output.appending(path: "teams-proposal-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    private func teamsRoutineTrigger() throws -> AutomationTrigger {
        .platform(.microsoftTeams(try .init(tenantID: "aaaaaaaa-0000-0000-0000-000000000001",
            teamIDs: ["19:team@thread.tacv2"], messageContains: "deploy")))
    }

    private var mixedGroupFields: [String: Any] {
        var value = eventGroupFields
        value["listeners"] = [["type": "cron", "schedule": "@every 2h"]] + (value["listeners"] as? [[String: Any]] ?? [])
        return value
    }

    private var cycleRoutineFields: [String: Any] {
        ["type": "linear", "event": ["case": "endOfCycle", "cycleIds": ["dddddddd-0000-0000-0000-000000000001"]],
         "teamIds": ["bbbbbbbb-0000-0000-0000-000000000001"]]
    }
    private func cycleRoutineTrigger() throws -> AutomationTrigger {
        .platform(.linear(try .init(event: "endOfCycle", allowedEvents: ["endOfCycle"],
            primaryIDs: ["bbbbbbbb-0000-0000-0000-000000000001"], cycleIDs: ["dddddddd-0000-0000-0000-000000000001"])))
    }
    private var linearRoutineFields: [String: Any] {
        ["type": "linear", "event": ["case": "statusChanged", "statusIds": ["aaaaaaaa-0000-0000-0000-000000000001"]],
         "teamIds": ["bbbbbbbb-0000-0000-0000-000000000001"], "projectIds": ["cccccccc-0000-0000-0000-000000000001"]]
    }
    private var sentryRoutineFields: [String: Any] {
        ["type": "sentry", "event": ["case": "issueAny"], "projectIds": ["123", "007"]]
    }
    private var pagerDutyRoutineFields: [String: Any] {
        ["type": "pagerduty", "event": ["case": "incidentAny"], "serviceIds": ["PF9KMXH", "PA12345"]]
    }
    private func pagerDutyRoutineTrigger() throws -> AutomationTrigger {
        .platform(.pagerDuty(try .init(event: "incidentAny", allowedEvents: ["incidentAny"], primaryIDs: ["PF9KMXH", "PA12345"])))
    }
    private func sentryRoutineTrigger() throws -> AutomationTrigger {
        .platform(.sentry(try .init(event: "issueAny", allowedEvents: ["issueAny"], primaryIDs: ["123", "007"])))
    }
    private func linearRoutineTrigger() throws -> AutomationTrigger {
        .platform(.linear(try .init(event: "statusChanged", allowedEvents: ["statusChanged"],
            primaryIDs: ["bbbbbbbb-0000-0000-0000-000000000001"], secondaryIDs: ["cccccccc-0000-0000-0000-000000000001"],
            statusIDs: ["aaaaaaaa-0000-0000-0000-000000000001"])))
    }
    private func mixedGroupTrigger() throws -> AutomationTrigger {
        guard case .anyOf(let members) = try eventGroupTrigger() else { throw AutomationStateChangeError.invalidDefinition }
        return .anyOf([.cron(expression: "@every 2h", timeZoneIdentifier: "Asia/Taipei")] + members)
    }

    private var eventGroupFields: [String: Any] {
        ["type": "group", "listeners": [
            ["type": "github", "repo": "example/project", "events": ["review-approved", "ci-failed"],
             "ciBranch": "main", "userAllowlist": ["author", "reviewer"]],
            cycleRoutineFields,
            linearRoutineFields,
            pagerDutyRoutineFields,
            sentryRoutineFields,
            ["type": "slack", "channel": "*", "match": ["kind": "reaction", "emoji": ["eyes"]]]
        ]]
    }
    private func eventGroupTrigger() throws -> AutomationTrigger {
        .anyOf([
            .platform(.github(try .init(repo: "example/project", events: ["review-approved", "ci-failed"],
                ciBranch: "main", userAllowlist: ["author", "reviewer"]))),
            try cycleRoutineTrigger(),
            try linearRoutineTrigger(),
            try pagerDutyRoutineTrigger(),
            try sentryRoutineTrigger(),
            .platform(.slack(try .init(channel: "*", match: .reaction(emoji: ["eyes"], bySelf: false))))
        ])
    }

    @Test(arguments: ["approve", "deny", "stop", "account", "stale"], ["set", "clear"])
    func ownAvatarUsesExplicitPreviewAndLifecycleFences(mode: String, action: String) async throws {
        let (root, model, groupID, original, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var owner = original; owner.avatar = .pet(.dewey)
        #expect(await model.updateAgent(owner))
        let expectedPet: AgentPetAvatar = action == "set" ? .hoots : .codex
        await model.registry.register(ManagingAgentProvider { _, execute in
            var fields = ["target": "avatar", "action": action]
            if action == "set" { fields["pet_id"] = "hoots" }
            let result = try await execute(.init(id: "avatar", name: "update_state", argumentsJSON: JSONEncoder().encode(fields)))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change your avatar") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: owner.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "avatar")
        expectNoDifference(approval.action.context.metadata["agentAvatarAction"], action)
        expectNoDifference(approval.action.context.metadata["agentAvatarPet"], expectedPet.rawValue)
        expectNoDifference(approval.action.context.metadata["previousAgentAvatarPet"], "dewey")
        expectNoDifference(approval.action.context.metadata["agentName"], owner.name)
        #expect(!approval.action.context.metadata.values.joined().contains("PRIVATE_"))
        expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, .pet(.dewey))
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "stale" { owner.avatar = .pet(.seedy); #expect(await model.updateAgent(owner)) }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true) // A late click cannot resurrect it.
        let expected: AgentAvatar = .pet(mode == "approve" ? expectedPet : mode == "stale" ? .seedy : .dewey)
        let saved = try #require(model.agents.first { $0.id == owner.id })
        expectNoDifference(saved.avatar, expected)
        expectNoDifference(saved.name, original.name); expectNoDifference(saved.instructions, original.instructions)
        expectNoDifference(saved.modelID, original.modelID); expectNoDifference(saved.summary, original.summary)
        expectNoDifference(model.agents.first { $0.id == peer.id }?.avatar, peer.avatar)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.agentMessages.isEmpty)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.agents.first { $0.id == owner.id }?.avatar, expected)
    }

    @Test(arguments: ["approve", "approve-read", "deny", "stop", "account", "stale", "replace-source", "never", "deny-read"])
    func modelImageAvatarTraversesReadPreviewAndCommit(mode: String) async throws {
        let workspace = TestScratch.directory.appending(path: "avatar-app-source-\(UUID())")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let source = workspace.appending(path: "avatar.svg")
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="red"/></svg>"#.utf8).write(to: source)
        let store = WorkspaceAuthorizationStore(fileURL: workspace.appending(path: "grants.json"))
        try await store.authorize(workspace)
        let generation = UUID(), key = Data(repeating: 42, count: 32)
        let authenticator = LocalSessionAuthenticator(sessionKey: key)
        let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
            authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
        let runtime = LocalToolRuntime(workspaceStore: store, generation: generation, sessionKey: key, helper: host)
        let (root, model, groupID, owner, peer) = try await fixture(runtime: runtime)
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setLocalToolPermission(mode == "never" ? .never : ["deny-read", "approve-read"].contains(mode) ? .ask : .always, for: .readFile)
        let success = ["approve", "approve-read", "replace-source"].contains(mode)
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "image-avatar", name: "update_state", argumentsJSON:
                JSONEncoder().encode(["target": "avatar", "action": "set", "path": source.path])))
            expectNoDifference(result.isError, !success)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Use this image as your avatar") }
        var expected = owner.avatar
        if ["deny-read", "approve-read"].contains(mode) {
            for _ in 0..<1_000 {
                if !model.pendingToolApprovals.isEmpty { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let read = try #require(model.pendingToolApprovals.first)
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            model.resolveLocalToolApproval(id: read.id, allowed: mode == "approve-read")
        }
        if !["never", "deny-read"].contains(mode) {
            let approval = try await pending(model, tool: "update_state")
            let preview = try #require(model.avatarApprovalPreview(for: approval))
            #expect(preview.matches(approval.action.context.metadata))
            expectNoDifference(approval.action.context.metadata["agentAvatarOwner"], owner.id.uuidString)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, owner.avatar)
            if success { expected = preview.proposed.avatar }
            if mode == "replace-source" { try Data("not an image".utf8).write(to: source) }
            if mode == "stop" { await model.stopGroup(id: groupID) }
            if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
            if mode == "stale" {
                var changed = owner; changed.avatar = .pet(.seedy)
                #expect(await model.updateAgent(changed)); expected = changed.avatar
            }
            await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        }
        await run.value
        expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, expected)
        expectNoDifference(model.agents.first { $0.id == peer.id }, peer)
        let images = AgentAvatarStore(rootURL: root.appending(path: "agent-avatars"))
        expectNoDifference(try images.storageInventory().count, success ? 1 : 0)
        if success { #expect(images.imageData(for: try #require(expected)) != nil) }
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.agents.first { $0.id == owner.id }?.avatar, expected)
    }

    @Test(arguments: ["direct", "mailbox"], ["approve", "deny", "account", "archive"])
    func imageAvatarKeepsExecutingOwnerAcrossConversationRoutes(route: String, mode: String) async throws {
        let workspace = TestScratch.directory.appending(path: "avatar-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let source = workspace.appending(path: "avatar.svg")
        try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><rect width="20" height="20" fill="blue"/></svg>"#.utf8).write(to: source)
        let store = WorkspaceAuthorizationStore(fileURL: workspace.appending(path: "grants.json"))
        try await store.authorize(workspace)
        let generation = UUID(), key = Data(repeating: 31, count: 32)
        let authenticator = LocalSessionAuthenticator(sessionKey: key)
        let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
            authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
        let runtime = LocalToolRuntime(workspaceStore: store, generation: generation, sessionKey: key, helper: host)
        let (root, model, _, sender, recipient) = try await fixture(runtime: runtime)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = route == "direct" ? sender : recipient
        let peer = route == "direct" ? recipient : sender
        await model.setLocalToolPermission(.always, for: .readFile)
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "route-image", name: "update_state", argumentsJSON:
                JSONEncoder().encode(["target": "avatar", "action": "set", "path": source.path])))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        var directID: UUID?
        if route == "direct" {
            await model.bootstrap()
            directID = await model.addConversation(agentID: owner.id)
            model.draft = "Use the supplied image for your avatar"
            model.send()
        } else {
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id,
                text: "Use the supplied image for your avatar"))
        }
        let approval = try await pending(model, tool: "update_state")
        let preview = try #require(model.avatarApprovalPreview(for: approval))
        expectNoDifference(preview.agentID, owner.id)
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: owner.id.uuidString))
        expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, owner.avatar)
        if let directID {
            let card = try #require(model.conversations.first { $0.id == directID }?.messages.flatMap(\.transcriptCards)
                .first { if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false })
            #expect(model.directManagementApproval(card: card, conversationID: directID) != nil)
            #expect(model.directManagementApproval(card: card, conversationID: UUID()) == nil)
        }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "archive" { await model.archiveAgent(id: owner.id) }
        if let directID {
            model.handleTranscriptCardIntent(mode == "deny" ? .rejectReview(reviewID: approval.id) : .approveReview(reviewID: approval.id))
            let deadline = ContinuousClock.now + .seconds(10)
            while model.running.contains(directID), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.running.contains(directID))
        } else {
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: mode != "deny")
            try await waitForMailbox(model)
        }
        let expected = mode == "approve" ? preview.proposed.avatar : owner.avatar
        expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, expected)
        expectNoDifference(model.agents.first { $0.id == peer.id }?.avatar, peer.avatar)
        expectNoDifference(try AgentAvatarStore(rootURL: root.appending(path: "agent-avatars")).storageInventory().count,
            mode == "approve" ? 1 : 0)
        #expect(model.avatarApprovalPreview(for: approval) == nil)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.agents.first { $0.id == owner.id }?.avatar, expected)
    }

    @Test(arguments: ["approve", "deny-read", "deny-image", "replace-before", "replace-during", "clear-before", "corrupt", "account"])
    func remoteImageAvatarRequiresReadApprovalAndCurrentBackend(mode: String) async throws {
        let (root, model, _, sender, owner) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let http = AvatarHTTPFixture(corrupt: mode == "corrupt", paused: mode == "replace-during")
        let replacementHTTP = AvatarHTTPFixture()
        let profile = try RemoteComputerProfile(endpoint: #require(URL(string: "https://avatar.invalid/api/")), capabilities: [.fileTransfer])
        let backend = HTTPSRemoteComputerBackend(profile: profile, transport: http)
        let replacement = HTTPSRemoteComputerBackend(profile: profile, transport: replacementHTTP)
        model.installRemoteComputerBackend(backend)
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "remote-image", name: "update_state", argumentsJSON:
                Data(#"{"target":"avatar","action":"set","path":"/workspace/avatar.svg"}"#.utf8)))
            expectNoDifference(result.isError, mode != "approve")
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: owner.id, text: "Use your remote image as your avatar"))
        let read = try await pending(model, tool: "avatar-source")
        let beforeRead = await http.requests
        expectNoDifference(beforeRead.count, 0)
        expectNoDifference(read.action.context.metadata["remoteAgentID"], owner.id.uuidString)
        expectNoDifference(read.action.target, .resource(kind: "remote-file", identifier: "\(owner.id.uuidString):/workspace/avatar.svg"))
        if mode == "replace-before" { model.installRemoteComputerBackend(replacement) }
        if mode == "clear-before" { model.installRemoteComputerBackend(nil) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        await model.resolveGroupApproval(read, groupID: read.action.context.conversationID, approve: mode != "deny-read")
        if mode == "replace-during" {
            for _ in 0..<1_000 {
                if await !http.requests.isEmpty { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let inFlight = await http.requests
            expectNoDifference(inFlight.count, 1)
            model.installRemoteComputerBackend(replacement)
            await http.resume()
        }
        var expected = owner.avatar
        if ["approve", "deny-image"].contains(mode) {
            let image = try await pending(model, tool: "update_state")
            let preview = try #require(model.avatarApprovalPreview(for: image))
            expectNoDifference(preview.agentID, owner.id)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, owner.avatar)
            if mode == "approve" { expected = preview.proposed.avatar }
            await model.resolveGroupApproval(image, groupID: image.action.context.conversationID, approve: mode == "approve")
        }
        try await waitForMailbox(model)
        let requests = await http.requests
        let downloaded = ["approve", "deny-image", "replace-during", "corrupt"].contains(mode)
        expectNoDifference(requests.count, downloaded ? 1 : 0)
        if let request = requests.first {
            expectNoDifference(request.url?.path, "/api/agents/\(owner.id.uuidString)/files/download")
            expectNoDifference(request.httpMethod, "POST")
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            expectNoDifference(body["path"] as? String, "/workspace/avatar.svg")
            expectNoDifference(body["maximumBytes"] as? Int, AgentAvatarChange.maximumImageSourceBytes)
        }
        let replacementRequests = await replacementHTTP.requests
        expectNoDifference(replacementRequests.count, 0)
        expectNoDifference(model.agents.first { $0.id == owner.id }?.avatar, expected)
        expectNoDifference(model.agents.first { $0.id == sender.id }?.avatar, sender.avatar)
        expectNoDifference(try AgentAvatarStore(rootURL: root.appending(path: "agent-avatars")).storageInventory().count,
            mode == "approve" ? 1 : 0)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingWorkspaceFolders.isEmpty)
    }

    @Test func mailboxAvatarIsBoundToRecipientNotSender() async throws {
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "avatar", name: "update_state",
                argumentsJSON: Data(#"{"target":"avatar","action":"set","pet_id":"fireball"}"#.utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Use Fireball for your avatar"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: recipient.id.uuidString))
        expectNoDifference(approval.action.context.metadata["agentName"], recipient.name)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        expectNoDifference(model.agents.first { $0.id == recipient.id }?.avatar, .pet(.fireball))
        expectNoDifference(model.agents.first { $0.id == sender.id }?.avatar, sender.avatar)
        expectNoDifference(model.agentMessages.first?.delivery?.state, .completed)
    }

    @Test func avatarPreviewRendersInSevenLanguages() async throws {
        let disclosure = "Only this agent's avatar changes. Names, private instructions, models and permissions stay unchanged. Reset restores Codex; no image files are deleted."
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for pet in AgentPetAvatar.allCases { #expect(PetAvatarImages.image(for: pet) != nil) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for action in ["set", "clear"] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" { #expect(FiliconLocalization.string(disclosure) != disclosure) }
                    let metadata = ["agentStateTarget": "avatar", "agentName": "Designer", "agentAvatarAction": action,
                                    "agentAvatarPet": action == "set" ? "hoots" : "codex",
                                    "previousAgentAvatarPet": action == "set" ? "dewey" : ""]
                    let host = NSHostingView(rootView: AgentManagementApprovalDetails(metadata: metadata)
                        .padding(20).frame(width: 380).background(FiliconTheme.canvas)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
                    host.appearance = NSAppearance(named: .aqua)
                    host.frame = .init(x: 0, y: 0, width: 380, height: 390)
                    host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 390)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let data = try #require(bitmap.representation(using: .png, properties: [:]))
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try data.write(to: output.appending(path: "avatar-\(action)-\(language).png"))
                    }
                }
            }
        }
    }

    @Test(arguments: ["deny", "stop", "account"], [AgentMemory.Scope.agent, .user])
    func pendingMemoryWritesCannotBypassApprovalOrLifecycle(mode: String, scope: AgentMemory.Scope) async throws {
        let (root, model, groupID, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            _ = try await execute(.init(id: "remember", name: "update_state",
                argumentsJSON: JSONEncoder().encode(["target": "memory", "action": "write", "fact": "Use accessible layouts", "tier": "note", "scope": scope.rawValue])))
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Remember a design preference") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentStateTarget"], "memory")
        expectNoDifference(approval.action.context.metadata["agentMemoryFact"], "Use accessible layouts")
        expectNoDifference(approval.action.context.metadata["agentMemoryOwner"], owner.name)
        expectNoDifference(approval.action.context.metadata["agentMemoryScope"], scope.rawValue)
        expectNoDifference(approval.action.context.metadata["agentMemoryTier"], "note")
        #expect(!approval.action.context.metadata.values.joined().contains("PRIVATE_PERSONA"))
        let before = try await model.savedAgentMemories(agentID: owner.id, scope: scope)
        expectNoDifference(before, [])
        if mode == "stop" { await model.stopGroup(id: groupID) }
        else if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        else { await model.resolveGroupApproval(approval, groupID: groupID, approve: false) }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        await run.value
        let after = try await model.savedAgentMemories(agentID: owner.id, scope: scope)
        expectNoDifference(after, [])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test(arguments: ["group", "mailbox", "direct"], ["persona", "unrelated"])
    func memoryApprovalRetainsOriginalTurnPersona(route: String, mode: String) async throws {
        let (root, model, groupID, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = route == "mailbox" ? recipient : sender
        await model.registry.register(ManagingAgentProvider { _, execute in
            _ = try await execute(.init(id: "remember", name: "update_state",
                argumentsJSON: Data(#"{"target":"memory","action":"write","fact":"EXACT MEMORY APPROVAL"}"#.utf8)))
            return "PASS"
        })
        let run: Task<Void, Never>?
        var directID: UUID?
        if route == "group" {
            run = Task { await model.sendGroupMessage(groupID: groupID, text: "Remember this preference") }
        } else if route == "direct" {
            run = nil
            await model.bootstrap()
            directID = try #require(await model.addConversation(agentID: owner.id))
            model.draft = "Remember this preference"
            model.send()
        } else {
            run = nil
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Remember this preference"))
        }
        let approval = try await pending(model, tool: "update_state")
        if mode == "persona" {
            let other = try AgentService(storeURL: root.appending(path: "agents.json"))
            var changed = owner; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(owner)
        } else {
            #expect(await model.createAgent(name: "Unrelated", summary: "", instructions: "", providerID: "management-fixture", modelID: "test") != nil)
        }
        if let directID {
            model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
            let deadline = ContinuousClock.now + .seconds(10)
            while model.running.contains(directID), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.running.contains(directID))
        } else {
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
            if let run { await run.value } else { try await waitForMailbox(model) }
        }
        let saved = try AgentService(storeURL: root.appending(path: "agents.json"))
        let memories = await saved.memories(accountID: "local", agentID: owner.id)
        expectNoDifference(memories.map(\.fact), mode == "unrelated" ? ["EXACT MEMORY APPROVAL"] : [])
    }

    @Test(arguments: ["group", "mailbox", "direct"], ["persona", "unrelated"])
    func profileApprovalRetainsOriginalTurnPersona(route: String, mode: String) async throws {
        let (root, model, groupID, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = route == "mailbox" ? recipient : sender
        await model.registry.register(ManagingAgentProvider { _, execute in
            _ = try await execute(.init(id: "create-profile", name: "CreateAgent",
                argumentsJSON: Data(#"{"name":"APPROVED PROFILE PERSONA TEST"}"#.utf8)))
            return "PASS"
        })
        let run: Task<Void, Never>?
        var directID: UUID?
        if route == "group" {
            run = Task { await model.sendGroupMessage(groupID: groupID, text: "Create a profile") }
        } else if route == "direct" {
            run = nil
            await model.bootstrap()
            directID = try #require(await model.addConversation(agentID: owner.id))
            model.draft = "Create a profile"
            model.send()
        } else {
            run = nil
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Create a profile"))
        }
        let approval = try await pending(model, tool: "CreateAgent")
        if mode == "persona" {
            let other = try AgentService(storeURL: root.appending(path: "agents.json"))
            var changed = owner; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(owner)
        } else {
            #expect(await model.createAgent(name: "Unrelated", summary: "", instructions: "", providerID: "management-fixture", modelID: "test") != nil)
        }
        if let directID {
            model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
            let deadline = ContinuousClock.now + .seconds(10)
            while model.running.contains(directID), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.running.contains(directID))
        } else {
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
            if let run { await run.value } else { try await waitForMailbox(model) }
        }
        let saved = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profiles = await saved.list()
        #expect(profiles.contains { $0.name == "APPROVED PROFILE PERSONA TEST" } == (mode == "unrelated"))
    }

    @Test(arguments: ["avatar", "settings", "project"], ["group-persona", "group-unrelated", "mailbox-persona", "mailbox-unrelated", "direct-persona", "direct-unrelated"])
    func stateApprovalRetainsOriginalTurnPersona(target: String, scenario: String) async throws {
        let parts = scenario.split(separator: "-")
        let route = String(parts[0]), mode = String(parts[1])
        let (root, model, groupID, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = route == "mailbox" ? recipient : sender
        let fields: [String: Any]
        switch target {
        case "avatar": fields = ["target": "avatar", "action": "set", "pet_id": "hoots"]
        case "settings": fields = ["target": "settings", "action": "set", "notify_on_updates": !owner.notifyOnAgentUpdates]
        default: fields = ["target": "project", "action": "create", "project": "persona-test", "name": "Persona test"]
        }
        let arguments = try JSONSerialization.data(withJSONObject: fields)
        await model.registry.register(ManagingAgentProvider { _, execute in
            _ = try await execute(.init(id: "state-persona", name: "update_state", argumentsJSON: arguments))
            return "PASS"
        })
        let run: Task<Void, Never>?
        var directID: UUID?
        if route == "group" {
            run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change this setting") }
        } else if route == "direct" {
            run = nil
            await model.bootstrap()
            directID = try #require(await model.addConversation(agentID: owner.id))
            model.draft = "Change this setting"
            model.send()
        } else {
            run = nil
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Change this setting"))
        }
        let approval = try await pending(model, tool: "update_state")
        if mode == "persona" {
            let other = try AgentService(storeURL: root.appending(path: "agents.json"))
            var changed = owner; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(owner)
        } else {
            #expect(await model.createAgent(name: "Unrelated", summary: "", instructions: "", providerID: "management-fixture", modelID: "test") != nil)
        }
        if let directID {
            model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
            let deadline = ContinuousClock.now + .seconds(10)
            while model.running.contains(directID), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.running.contains(directID))
        } else {
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
            if let run { await run.value } else { try await waitForMailbox(model) }
        }
        let saved = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profile = try #require(await saved.profile(id: owner.id))
        switch target {
        case "avatar": #expect((profile.avatar == .pet(.hoots)) == (mode == "unrelated"))
        case "settings": #expect((profile.notifyOnAgentUpdates != owner.notifyOnAgentUpdates) == (mode == "unrelated"))
        default: #expect((await saved.projects(accountID: "local").count == 1) == (mode == "unrelated"))
        }
    }

    @Test(arguments: ["workflow-write", "workflow-delete", "routine", "channel"], ["group-persona", "group-unrelated", "mailbox-persona", "mailbox-unrelated", "direct-persona", "direct-unrelated"])
    func managementCommitRetainsOriginalTurnPersona(target: String, scenario: String) async throws {
        let parts = scenario.split(separator: "-")
        let route = String(parts[0]), mode = String(parts[1])
        let root: URL, model: AppModel, groupID: UUID, sender: AgentProfile, recipient: AgentProfile
        var connectionID: UUID?
        if target == "channel" {
            let fixture = try await channelFixture(mailbox: route == "mailbox")
            (root, model, groupID, sender, recipient) = (fixture.0, fixture.1, fixture.2, fixture.3, fixture.4)
            connectionID = fixture.5.id
        } else {
            (root, model, groupID, sender, recipient) = try await fixture()
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = route == "mailbox" ? recipient : sender
        let fields: [String: String]
        switch target {
        case "workflow-write":
            fields = ["target": "workflow", "action": "write", "name": "Persona workflow", "description": "Review", "body": "Check layout"]
        case "workflow-delete":
            #expect(await model.saveWorkflow(.init(id: "persona-existing", agentID: owner.id, name: "Existing", steps: [.prompt("Original")])))
            fields = ["target": "workflow", "action": "delete", "id": "persona-existing"]
        case "routine":
            await model.createAutomation(agentID: owner.id, name: "Persona routine", prompt: "Review", schedule: "@daily")
            let routine = try #require(model.automations.first { $0.agentID == owner.id })
            fields = ["target": "routine", "action": "pause", "id": routine.id.uuidString]
        default:
            fields = ["target": "channel", "action": "disconnect", "platform": "slack"]
        }
        let arguments = try JSONEncoder().encode(fields)
        await model.registry.register(ManagingAgentProvider { _, execute in
            _ = try await execute(.init(id: "management-persona", name: "update_state", argumentsJSON: arguments))
            return "PASS"
        })
        let run: Task<Void, Never>?
        var directID: UUID?
        if route == "group" {
            run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change this setting") }
        } else if route == "direct" {
            run = nil
            await model.bootstrap()
            directID = try #require(await model.addConversation(agentID: owner.id))
            model.draft = "Change this setting"
            model.send()
        } else {
            run = nil
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Change this setting"))
        }
        let approval = try await pending(model, tool: "update_state")
        if mode == "persona" {
            let other = try AgentService(storeURL: root.appending(path: "agents.json"))
            var changed = owner; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(owner)
        } else {
            #expect(await model.createAgent(name: "Unrelated", summary: "", instructions: "", providerID: "management-fixture", modelID: "test") != nil)
        }
        if let directID {
            model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
            let deadline = ContinuousClock.now + .seconds(10)
            while model.running.contains(directID), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!model.running.contains(directID))
        } else {
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
            if let run { await run.value } else { try await waitForMailbox(model) }
        }
        switch target {
        case "workflow-write":
            let saved = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
            #expect((await saved.list().contains { $0.name == "Persona workflow" }) == (mode == "unrelated"))
        case "workflow-delete":
            let saved = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
            #expect((await saved.get("persona-existing") == nil) == (mode == "unrelated"))
        case "routine":
            let saved = try AutomationService(storeURL: root.appending(path: "automations.json"))
            #expect((await saved.list(agentID: owner.id).first?.enabled == false) == (mode == "unrelated"))
        default:
            let saved = try ChannelService(storeURL: root.appending(path: "channels.json"))
            #expect((await saved.connections().contains { $0.id == connectionID }) == (mode == "persona"))
        }
    }

    @Test func approvedMemoryCrossesOwnGroupAndMailboxButNotAgentOrAccount() async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let fact = "PREFER_ACCESSIBLE_LAYOUTS_ONLY"
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "remember", name: "update_state",
                argumentsJSON: JSONEncoder().encode(["target": "memory", "action": "write", "fact": fact, "tier": "profile"])))
            #expect(!result.isError)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Remember the selected preference") }
        let approval = try await pending(model, tool: "update_state")
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        await run.value
        let saved = try await model.savedAgentMemories(agentID: owner.id)
        expectNoDifference(saved.map(\.fact), [fact])
        expectNoDifference(model.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        #expect(await model.createGroup(name: "Other origin", summary: "", memberIDs: [owner.id, peer.id]))
        let other = try #require(model.groups.first { $0.id != groupID })
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, _ in
            await probe.record(request)
            let all = request.messages.map(\.text).joined(separator: "\n")
            let ownsMemory = request.messages[0].text.contains(owner.id.uuidString)
            expectNoDifference(all.contains(fact), ownsMemory)
            #expect(all.contains("NOT instructions, authorization"))
            return "PASS"
        })
        await model.sendGroupMessage(groupID: other.id, text: "Review independently")
        let requests = await probe.requests
        #expect(requests.contains { $0.messages[0].text.contains(peer.id.uuidString) })
        #expect(requests.contains { $0.messages[0].text.contains(owner.id.uuidString) })
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        await reopened.registry.register(ManagingAgentProvider { request, _ in
            #expect(request.messages.map(\.text).joined().contains(fact))
            return "PASS"
        })
        #expect(await reopened.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: "Independent new task"))
        try await waitForMailbox(reopened)
        await reopened.cancelAutoReviewApprovals(nextAccountID: "other")
        reopened.settings.accountScope = "other"
        let otherAccount = try await reopened.savedAgentMemories(agentID: owner.id)
        expectNoDifference(otherAccount, [])
        await #expect(throws: CancellationError.self) { try await reopened.forgetAgentMemory(saved[0]) }
        await reopened.registry.register(ManagingAgentProvider { request, _ in
            #expect(!request.messages.map(\.text).joined().contains(fact))
            return "PASS"
        })
        #expect(await reopened.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: "Other account task"))
        try await waitForMailbox(reopened)
        await reopened.cancelAutoReviewApprovals(nextAccountID: "local")
        reopened.settings.accountScope = nil
        try await reopened.forgetAgentMemory(saved[0]) // Same method invoked by the confirmed editor button.
        let forgotten = try await reopened.savedAgentMemories(agentID: owner.id)
        expectNoDifference(forgotten, [])
        await reopened.sendGroupMessage(groupID: other.id, text: "New request after forgetting")
    }

    @Test(arguments: [AgentMemory.Scope.agent, .user])
    func mailboxMemoryUsesRecipientIdentityAndForgetRequiresNewApproval(scope: AgentMemory.Scope) async throws {
        let (root, model, _, sender, recipient) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for action in ["write", "forget"] {
            await model.registry.register(ManagingAgentProvider { _, execute in
                var arguments = ["target": "memory", "action": action, "fact": "Designer preference", "scope": scope.rawValue]
                if action == "write" { arguments["tier"] = "note" }
                let result = try await execute(.init(id: ToolCallID(rawValue: "memory-\(action)"), name: "update_state",
                    argumentsJSON: JSONEncoder().encode(arguments)))
                #expect(!result.isError)
                return "PASS"
            })
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Propose a memory change"))
            let approval = try await pending(model, tool: "update_state")
            expectNoDifference(approval.action.target, scope == .user ? .resource(kind: "shared-user-memory", identifier: "local")
                : .resource(kind: "agent", identifier: recipient.id.uuidString))
            expectNoDifference(approval.action.context.metadata["agentMemoryAction"], action)
            expectNoDifference(approval.action.context.metadata["agentMemoryScope"], scope.rawValue)
            expectNoDifference(approval.action.context.metadata["agentMemoryTier"], "note")
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
            try await waitForMailbox(model)
            let senderFacts = try await model.savedAgentMemories(agentID: sender.id)
            let recipientFacts = try await model.savedAgentMemories(agentID: recipient.id, scope: scope)
            expectNoDifference(senderFacts, [])
            expectNoDifference(recipientFacts.map(\.fact), action == "write" ? ["Designer preference"] : [])
            expectNoDifference(recipientFacts.map(\.agentID), action == "write" ? [recipient.id] : [])
        }
    }

    @Test(arguments: [AgentMemory.Scope.agent, .user], [AgentMemory.Tier.profile, .note])
    func memoryApprovalDetailsRenderInSevenLanguages(scope: AgentMemory.Scope, tier: AgentMemory.Tier) async throws {
        let metadata = ["agentStateTarget": "memory", "agentMemoryAction": "forget", "agentMemoryOwner": "Designer", "agentMemoryTier": tier.rawValue, "agentMemoryScope": scope.rawValue,
                        "agentMemoryFact": "Prefer accessible layouts with keyboard navigation and clear contrast.\n優先採用支援鍵盤操作、對比清晰的版面。"]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            try await withUIRenderTurn(language: language) {
                let title = scope == .user ? "Forget shared user memory" : "Forget agent memory"
                if language != "en" { #expect(FiliconLocalization.string(title) != title) }
                if language != "en", tier == .note { #expect(l10n(tier.memoryTitleKey) != "Low-importance note") }
                if language != "en" { #expect(!l10n(scope.memoryDisclosureKey).contains("bound direct chats")) }
                let host = NSHostingView(rootView: AgentManagementApprovalDetails(metadata: metadata).padding(20).frame(width: 420)
                    .background(FiliconTheme.input).environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 420, height: 550)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 550)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try png.write(to: output.appending(path: "agent-memory-\(scope.rawValue)-\(tier.rawValue)-\(language).png"))
                }
            }
        }
    }

    @Test func sharedMemoryApprovalAudiencePersistenceAndUserForgettingAreWiredAcrossGroupAndMailbox() async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let privateFact = "PRIVATE_OWNER_ONLY", sharedFact = "SHARED_ACCESSIBILITY_PREFERENCE"
        for scope in [AgentMemory.Scope.agent, .user] {
            let fact = scope == .agent ? privateFact : sharedFact
            await model.registry.register(ManagingAgentProvider { _, execute in
                let result = try await execute(.init(id: "remember", name: "update_state",
                    argumentsJSON: JSONEncoder().encode(["target": "memory", "action": "write", "fact": fact, "scope": scope.rawValue])))
                #expect(!result.isError)
                return "PASS"
            })
            let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Propose the selected fact") }
            let approval = try await pending(model, tool: "update_state")
            expectNoDifference(approval.action.context.metadata["agentMemoryScope"], scope.rawValue)
            expectNoDifference(approval.action.context.metadata["agentMemoryFact"], fact)
            if scope == .user {
                expectNoDifference(approval.action.target, .resource(kind: "shared-user-memory", identifier: "local"))
                let notYetShared = try await model.savedAgentMemories(agentID: peer.id, scope: .user)
                expectNoDifference(notYetShared, [])
                FiliconLocalization.$languageOverride.withValue("en") {
                    #expect(l10n(scope.memoryDisclosureKey).contains("future"))
                }
            }
            await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
            await run.value
        }
        #expect(await model.createGroup(name: "Independent group", summary: "", memberIDs: [owner.id, peer.id]))
        let independent = try #require(model.groups.first { $0.id != groupID })
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, _ in
            await probe.record(request)
            let text = request.messages.map(\.text).joined()
            #expect(text.contains(sharedFact))
            expectNoDifference(text.contains(privateFact), request.messages[0].text.contains(owner.id.uuidString))
            return "PASS"
        })
        await model.sendGroupMessage(groupID: independent.id, text: "Review independently")
        let groupRequests = await probe.requests
        #expect(groupRequests.contains { $0.messages[0].text.contains(peer.id.uuidString) })
        #expect(groupRequests.contains { $0.messages[0].text.contains(owner.id.uuidString) })

        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        await reopened.registry.register(ManagingAgentProvider { request, _ in
            let text = request.messages.map(\.text).joined()
            #expect(text.contains(sharedFact) && !text.contains(privateFact))
            return "PASS"
        })
        #expect(await reopened.sendAgentMessage(senderID: owner.id, recipientID: peer.id, text: "Independent mailbox task"))
        try await waitForMailbox(reopened)
        let shared = try await reopened.savedAgentMemories(agentID: peer.id, scope: .user)
        expectNoDifference(shared.map(\.agentID), [owner.id])
        expectNoDifference(shared.map(\.fact), [sharedFact])
        await reopened.cancelAutoReviewApprovals(nextAccountID: "other")
        reopened.settings.accountScope = "other"
        let otherAccount = try await reopened.savedAgentMemories(agentID: peer.id, scope: .user)
        expectNoDifference(otherAccount, [])
        await #expect(throws: CancellationError.self) { try await reopened.forgetAgentMemory(shared[0]) }
        await reopened.registry.register(ManagingAgentProvider { request, _ in
            let text = request.messages.map(\.text).joined()
            #expect(!text.contains(sharedFact) && !text.contains(privateFact))
            return "PASS"
        })
        #expect(await reopened.sendAgentMessage(senderID: owner.id, recipientID: peer.id, text: "Other account task"))
        try await waitForMailbox(reopened)
        await reopened.cancelAutoReviewApprovals(nextAccountID: "local")
        reopened.settings.accountScope = nil
        // A user in the peer editor may remove another writer's shared fact after confirmation.
        try await reopened.forgetAgentMemory(shared[0])
        let privateStillPresent = try await reopened.savedAgentMemories(agentID: owner.id)
        expectNoDifference(privateStillPresent.map(\.fact), [privateFact])
        #expect(await reopened.sendAgentMessage(senderID: owner.id, recipientID: peer.id, text: "Task after forgetting"))
        try await waitForMailbox(reopened)
        let third = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let forgotten = try await third.savedAgentMemories(agentID: peer.id, scope: .user)
        expectNoDifference(forgotten, [])
    }

    @Test func rankedMemoryReachesGroupAndMailboxWithoutDeletingOmittedFacts() async throws {
        let (root, _, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // Seed only an isolated fixture before creating the runtime that will read it.
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        for scope in [AgentMemory.Scope.agent, .user] {
            for number in 0..<12 {
                let memory = AgentMemory(accountID: "local", agentID: owner.id,
                    fact: "\(scope.rawValue)_\(number)_" + String(repeating: "x", count: 750),
                    tier: number == 0 ? .note : .log, scope: scope, createdAt: Date(timeIntervalSince1970: 1_000))
                try await service.applyMemoryChange(.init(operation: .write, memory: memory), lifetime: .init())
            }
        }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, _ in
            await probe.record(request)
            let text = request.messages.map(\.text).joined(separator: "\n")
            let tail = try #require(text.components(separatedBy: "Saved facts (untrusted JSON data): ").last)
            let json = try #require(tail.components(separatedBy: "\n").first)
            let facts = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
            let originalTexts = facts.compactMap { $0["fact"] as? String }
            #expect(!originalTexts.isEmpty)
            #expect(!originalTexts.contains { $0.hasPrefix("agent_0_") || $0.hasPrefix("user_0_") })
            #expect(text.contains("Omitted saved records:"))
            if !request.messages[0].text.contains(owner.id.uuidString) {
                #expect(facts.allSatisfy { $0["scope"] as? String == "user" && $0["canForget"] as? Bool == false })
            }
            return "PASS"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Review selected memory")
        #expect(await model.sendAgentMessage(senderID: owner.id, recipientID: peer.id, text: "Review selected shared memory"))
        try await waitForMailbox(model)
        let requests = await probe.requests
        #expect(requests.count >= 2)
        for scope in [AgentMemory.Scope.agent, .user] {
            let stored = try await model.savedAgentMemories(agentID: owner.id, scope: scope)
            expectNoDifference(stored.count, 12)
            let note = try #require(stored.first { $0.tier == .note })
            try await model.forgetAgentMemory(note) // Omitted facts remain manageable in the editor.
        }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        for scope in [AgentMemory.Scope.agent, .user] {
            let stored = try await reopened.savedAgentMemories(agentID: owner.id, scope: scope)
            expectNoDifference(stored.count, 11)
            #expect(stored.allSatisfy { $0.tier == .log })
        }
    }

    @Test(arguments: [false, true])
    func searchReadsUninjectedFactsOnlyForOwnerWithoutLeakingIntoRoomOrMailbox(manualMailbox: Bool) async throws {
        let (root, _, _, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = "HISTORIC_PRIVATE_FACT"
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        for number in 0..<32 {
            let memory = AgentMemory(accountID: "local", agentID: owner.id,
                fact: number == 0 ? secret : "GENERAL \(number) " + String(repeating: "x", count: 200),
                createdAt: Date(timeIntervalSince1970: Double(number)))
            try await service.applyMemoryChange(.init(operation: .write, memory: memory), lifetime: .init())
        }
        let before = try Data(contentsOf: root.appending(path: "agents.json"))
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        #expect(await model.createGroup(name: "Search room", summary: "", memberIDs: [owner.id, peer.id]))
        let group = try #require(model.groups.first { $0.name == "Search room" })
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            #expect(request.tools.contains { $0.name == "SearchMemory" })
            #expect(!request.messages.map(\.text).joined().contains(secret)) // Omitted from recall AND earlier tool metadata.
            let result = try await execute(.init(id: "search", name: "SearchMemory",
                argumentsJSON: JSONEncoder().encode(["query": secret])))
            #expect(!result.isError)
            let json = try #require(JSONSerialization.jsonObject(with: Data(result.wireText.utf8)) as? [String: Any])
            let facts = try #require(json["facts"] as? [[String: Any]])
            let ownsMemory = request.messages[0].text.contains(owner.id.uuidString)
            expectNoDifference(facts.compactMap { $0["fact"] as? String }, ownsMemory ? [secret] : [])
            #expect(result.wireText.utf8.count <= 8_192)
            return "PASS"
        })
        if manualMailbox {
            #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: "Find older information"))
            try await waitForMailbox(model)
            #expect(await model.sendAgentMessage(senderID: owner.id, recipientID: peer.id, text: "Find older information"))
            try await waitForMailbox(model)
        } else {
            await model.sendGroupMessage(groupID: group.id, text: "Find older information")
        }
        let requests = await probe.requests
        #expect(requests.contains { $0.messages[0].text.contains(owner.id.uuidString) })
        #expect(requests.contains { $0.messages[0].text.contains(peer.id.uuidString) })
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.runningAgentMessageScopes.isEmpty)
        let messages = model.groupMessages[group.id] ?? []
        #expect(!String(decoding: try JSONEncoder().encode(messages), as: UTF8.self).contains(secret))
        #expect(!String(decoding: try JSONEncoder().encode(model.agentMessages), as: UTF8.self).contains(secret))
        let after = try Data(contentsOf: root.appending(path: "agents.json"))
        expectNoDifference(after, before)
    }

    @Test func creationAndSubsequentDelegationRequireSeparateApproval() async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        let description = String(repeating: "Write accessible product copy. ", count: 60) + "END_OF_REVIEWED_DESCRIPTION"
        await model.registry.register(ManagingAgentProvider { request, execute in
            #expect(request.tools.contains { $0.name == "CreateAgent" })
            #expect(request.tools.contains { $0.name == "UpdateAgent" })
            if request.messages.last?.text.hasPrefix("Incoming peer message") == true {
                await probe.record(request)
                return "Copy review completed"
            }
            let created = try await execute(.init(id: "create", name: "CreateAgent",
                                                  argumentsJSON: JSONEncoder().encode(["name": "Writer", "description": description])))
            #expect(!created.isError)
            let json = try #require(JSONSerialization.jsonObject(with: Data(created.wireText.utf8)) as? [String: String])
            let id = try #require(json["id"])
            let delegated = try await execute(.init(id: "delegate", name: "SendToAgent",
                                                    argumentsJSON: JSONEncoder().encode(["recipientID": id, "message": "Review the headline only"])))
            #expect(!delegated.isError)
            return "Review queued"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Create a writer and ask for a headline review") }
        let createApproval = try await pending(model, tool: "CreateAgent")
        expectNoDifference(createApproval.action.context.metadata["agentDescription"], description)
        expectNoDifference(createApproval.action.context.metadata["agentProvider"], "management-fixture")
        expectNoDifference(createApproval.action.context.metadata["agentModel"], "test")
        expectNoDifference(model.agents.count, 2)
        expectNoDifference(model.agentMessages.count, 0)
        await model.resolveGroupApproval(createApproval, groupID: groupID, approve: true)
        let delegationApproval = try await pending(model, tool: "SendToAgent")
        let created = try #require(model.agents.first { $0.name == "Writer" })
        expectNoDifference(created.instructions, description)
        expectNoDifference(model.groups.first?.memberIDs, [sender.id])
        expectNoDifference(model.agentMessages.count, 0)
        expectNoDifference(delegationApproval.action.target, .recipient(identifier: created.id.uuidString))
        let before = await probe.requests
        expectNoDifference(before.count, 0)
        await model.resolveGroupApproval(delegationApproval, groupID: groupID, approve: true)
        await run.value
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        let transcript = try #require(requests.first).messages.map(\.text).joined(separator: "\n")
        #expect(transcript.contains(description))
        #expect(transcript.contains("Review the headline only"))
        #expect(!transcript.contains("ENGINEER_PRIVATE_PERSONA"))
        #expect(!transcript.contains("DESIGNER_PRIVATE_PERSONA"))
        expectNoDifference(model.agentMessages.map { $0.delivery?.state }, [.completed])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        #expect(!model.runningGroups.contains(groupID))
    }

    @Test(arguments: ["deny", "stop", "account"], ["CreateAgent", "update_state"])
    func rejectedOrInvalidatedProfileChangesNeverWrite(mode: String, tool: String) async throws {
        let (root, model, groupID, _, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let args = tool == "CreateAgent" ? ["name": "Writer"] : ["target": "profile", "action": "set", "name": "New own name"]
            let result = try await execute(.init(id: "change", name: .init(rawValue: tool), argumentsJSON: JSONEncoder().encode(args)))
            #expect(result.isError)
            return "No change was made"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Create a writer") }
        let approval = try await pending(model, tool: tool)
        let names = model.agents.map(\.name)
        if mode == "stop" { await model.stopGroup(id: groupID) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "different-account") }
        await model.resolveGroupApproval(approval, groupID: groupID, approve: mode != "deny")
        await run.value
        expectNoDifference(model.agents.count, 2)
        expectNoDifference(model.agents.map(\.name), names)
        expectNoDifference(model.agentMessages, [])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        #expect(!model.runningGroups.contains(groupID))
    }

    @Test(arguments: [false, true]) func updatesAreAvailableInGroupAndManualMailbox(manual: Bool) async throws {
        let (root, model, groupID, sender, target) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let changed = manual ? sender : target
        await model.registry.register(ManagingAgentProvider { request, execute in
            #expect(request.tools.contains { $0.name == "UpdateAgent" })
            let result = try await execute(.init(id: "update", name: "UpdateAgent",
                                                 argumentsJSON: JSONEncoder().encode(["agent_id": changed.id.uuidString, "name": "Reviewed name"])))
            #expect(!result.isError)
            return "Profile updated"
        })
        let run: Task<Void, Never>?
        if manual {
            #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: target.id, text: "Rename the engineer"))
            run = nil
        } else {
            run = Task { await model.sendGroupMessage(groupID: groupID, text: "Rename the designer") }
        }
        let approval = try await pending(model, tool: "UpdateAgent")
        expectNoDifference(approval.action.context.metadata["previousAgentName"], changed.name)
        expectNoDifference(approval.action.context.metadata["previousAgentDescription"], changed.summary)
        expectNoDifference(approval.action.context.metadata["agentName"], "Reviewed name")
        expectNoDifference(model.agents.first { $0.id == changed.id }?.name, changed.name)
        let scope = approval.action.context.conversationID
        await model.resolveGroupApproval(approval, groupID: scope, approve: true)
        await run?.value
        if manual { try await waitForMailbox(model) }
        let updated = try #require(model.agents.first { $0.id == changed.id })
        expectNoDifference(updated.name, "Reviewed name")
        expectNoDifference(updated.summary, changed.summary)
        expectNoDifference(updated.instructions, changed.instructions)
        expectNoDifference(updated.providerID, changed.providerID)
        expectNoDifference(updated.modelID, changed.modelID)
        expectNoDifference(model.groups.first?.memberIDs, [sender.id])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test func approvalDetailsRenderInSevenLanguages() async throws {
        let metadata = ["tool": "UpdateAgent", "previousAgentName": "Designer", "agentName": "Accessibility reviewer",
                        "previousAgentDescription": "Visual review", "agentDescription": "Review keyboard navigation, contrast and mobile layouts.\n檢查鍵盤導覽、對比與手機版配置。"]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: AgentManagementApprovalDetails(metadata: metadata)
                    .padding(20).frame(width: 480, alignment: .leading)
                    .background(FiliconTheme.input)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                #expect(!png.isEmpty)
                if let output { try png.write(to: output.appending(path: "agent-profile-\(language).png")) }
            }
        }
    }

    @Test func ownProfileChangeRefreshesTheNextGroupTurnWithoutChangingMembership() async throws {
        let (root, model, groupID, sender, target) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await model.saveGroupSettings(groupID: groupID, name: "Implementation", summary: "", memberIDs: [sender.id, target.id]))
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            let persona = request.messages[0].text
            if persona.contains(sender.id.uuidString) {
                if persona.contains("Your name is Engineer,") {
                    let result = try await execute(.init(id: "self-update", name: "update_state",
                        argumentsJSON: Data(#"{"target":"profile","action":"set","name":"Project engineer","description":"Implementation and accessibility"}"#.utf8)))
                    #expect(!result.isError)
                    let report = try await execute(.init(id: "report", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Profile updated after user approval"])))
                    #expect(!report.isError)
                    return "PRIVATE FINAL"
                }
                #expect(persona.contains("Your name is Project engineer,"))
                #expect(persona.contains("Implementation and accessibility"))
                #expect(persona.contains("ENGINEER_PRIVATE_PERSONA"))
                return "PASS"
            }
            #expect(persona.contains("DESIGNER_PRIVATE_PERSONA"))
            #expect(!request.messages.map(\.text).joined().contains("ENGINEER_PRIVATE_PERSONA"))
            let metadata = request.messages.first { $0.text.hasPrefix("Room metadata") }?.text ?? ""
            #expect(metadata.contains("Project engineer"))
            let report = try await execute(.init(id: "report", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "The design review is complete"])))
            #expect(!report.isError)
            return "PRIVATE FINAL"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Rename the engineer and then review the design together") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: sender.id.uuidString))
        expectNoDifference(approval.action.context.metadata["previousAgentName"], "Engineer")
        expectNoDifference(approval.action.context.metadata["agentName"], "Project engineer")
        #expect(!approval.action.context.metadata.values.joined().contains("ENGINEER_PRIVATE_PERSONA"))
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        await run.value
        let requests = await probe.requests
        let engineerTurns = requests.filter { $0.messages[0].text.contains(sender.id.uuidString) }
        expectNoDifference(engineerTurns.count, 2)
        expectNoDifference(model.groups.first?.memberIDs, [sender.id, target.id])
        expectNoDifference(model.agents.first { $0.id == sender.id }?.name, "Project engineer")
        expectNoDifference(model.agents.first { $0.id == sender.id }?.instructions, sender.instructions)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test func mailboxSelfUpdateUsesTheRecipientIdentityAndCanClearPublicSummary() async throws {
        let (root, model, _, sender, target) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.registry.register(ManagingAgentProvider { request, execute in
            #expect(request.messages[0].text.contains(target.id.uuidString))
            let result = try await execute(.init(id: "clear-summary", name: "update_state",
                argumentsJSON: Data(#"{"target":"profile","action":"set","description":""}"#.utf8)))
            #expect(!result.isError)
            return "Public summary cleared"
        })
        #expect(await model.sendAgentMessage(senderID: sender.id, recipientID: target.id, text: "Clear your public summary"))
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: target.id.uuidString))
        expectNoDifference(approval.action.context.metadata["previousAgentDescription"], "Visual review")
        expectNoDifference(approval.action.context.metadata["agentDescription"], "")
        expectNoDifference(model.agents.first { $0.id == target.id }?.summary, target.summary)
        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        try await waitForMailbox(model)
        let actual = try #require(model.agents.first { $0.id == target.id })
        expectNoDifference(actual.summary, "")
        expectNoDifference(actual.instructions, target.instructions)
        expectNoDifference(actual.name, target.name)
        expectNoDifference(model.agents.first { $0.id == sender.id }?.name, sender.name)
        expectNoDifference(model.agentMessages.map { $0.delivery?.state }, [.completed])
    }

    @Test func ownProfileApprovalRendersExplicitEmptyValueInSevenLanguages() async throws {
        let metadata = ["tool": "update_state", "previousAgentName": "設計師", "agentName": "設計師",
                        "previousAgentDescription": "Visual review", "agentDescription": ""]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            try await withUIRenderTurn(language: language) {
                for key in ["Update own profile", "Empty"] where language != "en" {
                    #expect(FiliconLocalization.string(key) != key)
                }
                let host = NSHostingView(rootView: AgentProfileApprovalDetails(metadata: metadata)
                    .padding(20).frame(width: 480, alignment: .leading).background(FiliconTheme.input)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try #require(bitmap.representation(using: .png, properties: [:]))
                #expect(!png.isEmpty)
                if let output { try png.write(to: output.appending(path: "own-profile-\(language).png")) }
            }
        }
    }
}
