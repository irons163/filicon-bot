import AppKit
import SwiftUI
import Foundation
import Testing
import CustomDump
import Combine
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

private actor ClosingReminderGate {
    private(set) var waiting = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async {
        waiting = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor ManagementChangeSequence {
    private var count = 0
    func next() -> Int { defer { count += 1 }; return count }
}

private actor ManagementSettingsCallGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isWaiting = false
    private(set) var failures: [Bool] = []
    func hold() async {
        await withCheckedContinuation { continuation = $0; isWaiting = true }
    }
    func open() { continuation?.resume(); continuation = nil }
    func recordFailure(_ failed: Bool) { failures.append(failed) }
}

@Suite("Agent profile tools app integration", .timeLimit(.minutes(1)))
@MainActor struct AgentManagementAppIntegrationTests {
    private func fixture(root: URL? = nil, runtime: LocalToolRuntime? = nil,
                         quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> (URL, AppModel, UUID, AgentProfile, AgentProfile) {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "filicon-profile-app-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime,
            quotaFaultInjector: quotaFaultInjector)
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

    @Test(arguments: ["binding-aba", "legacy-hide-aba", "duplicate-aba", "rename"], [false, true])
    func sidebarSettingsKeepOriginalBindingThroughoutApproval(mode: String, hidden: Bool) async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = try #require(try await store.conversation(id: chatID))
        let originalVisibility = model.agentSidebarVisibility
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "sidebar-binding-review", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":false,\"hidden_from_sidebar\":\(hidden)}".utf8)))
            expectNoDifference(result.isError, mode != "rename")
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change your sidebar visibility and notification preference") }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], chatID.uuidString)
        // Save through AppModel's own repository so its native binding fences
        // observe each change; an independent writer is outside that contract.
        func saveChatMutation(binding: DirectConversationAgentBinding?, hiddenAt: Date?, title: String) async throws {
            let index = try #require(model.conversations.firstIndex(where: { $0.id == chatID }))
            model.conversations[index].agentBinding = binding
            model.conversations[index].hiddenAt = hiddenAt
            model.renameConversation(id: chatID, title: title)
            for _ in 0..<1_000 {
                if let saved = try await store.conversation(id: chatID), saved.title == title {
                    expectNoDifference(saved.agentBinding, binding)
                    expectNoDifference(saved.hiddenAt, hiddenAt)
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw PendingApprovalError.stale("Chat mutation did not save")
        }
        switch mode {
        case "binding-aba":
            try await saveChatMutation(binding: .init(accountID: "local", agentID: peer.id), hiddenAt: original.hiddenAt, title: "Temporarily rebound")
            try await saveChatMutation(binding: original.agentBinding, hiddenAt: original.hiddenAt, title: "Restored binding")
        case "legacy-hide-aba":
            try await saveChatMutation(binding: original.agentBinding, hiddenAt: Date(timeIntervalSince1970: 200), title: "Temporarily hidden")
            try await saveChatMutation(binding: original.agentBinding, hiddenAt: original.hiddenAt, title: "Restored legacy visibility")
        case "duplicate-aba":
            let duplicate = try #require(await model.addConversation(agentID: owner.id))
            model.deleteConversation(id: duplicate)
            for _ in 0..<1_000 {
                if try await store.conversation(id: duplicate) == nil { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let removed = try await store.conversation(id: duplicate)
            expectNoDifference(removed, nil)
        default:
            try await saveChatMutation(binding: original.agentBinding, hiddenAt: original.hiddenAt, title: "Renamed during approval")
        }
        let beforeApproval = try await store.conversation(id: chatID)
        await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
        await run.value
        let savedChat = try await store.conversation(id: chatID)
        expectNoDifference(savedChat, beforeApproval)
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, mode != "rename")
        expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, mode != "rename")
        if mode == "rename" {
            expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, hidden)
        } else {
            expectNoDifference(model.agentSidebarVisibility, originalVisibility)
            expectNoDifference(reopened.agentSidebarVisibility, originalVisibility)
            expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, !hidden)
        }
    }

    @Test(arguments: ["account-binding-aba", "agent-binding-aba", "legacy-hide-aba", "duplicate-aba", "rename", "messages", "off-page", "page-eviction"],
          [("approval", false), ("approval", true), ("quota", false), ("quota", true)])
    func sidebarSettingsRevokeUnsavedOwnerChanges(mode: String, timing: (stage: String, hidden: Bool)) async throws {
        let (stage, hidden) = timing
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-sidebar-unsaved-owner-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root)
        defer { barrier.open(); try? FileManager.default.removeItem(at: root) }
        let (_, model, groupID, owner, peer) = try await fixture(root: root, quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let originalChat = try #require(try await store.conversation(id: chatID))
        let originalVisibility = model.agentSidebarVisibility
        let originalAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let profiles = await originalAgents.currentSnapshot().agents
        if mode == "off-page" { model.conversations.removeAll { $0.id == chatID } }
        let success = ["rename", "messages", "off-page", "page-eviction"].contains(mode)
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "sidebar-unsaved-owner", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":false,\"hidden_from_sidebar\":\(hidden)}".utf8)))
            expectNoDifference(result.isError, !success)
            return "PASS"
        })
        let startedAt = Date()
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Change your sidebar visibility and notification preference") }
        defer { run.cancel() }
        let approval = try await pending(model, tool: "update_state")
        expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], chatID.uuidString)
        if stage == "quota" {
            barrier.arm(conversationID: chatID)
            await model.resolveGroupApproval(approval, groupID: groupID, approve: true)
            let deadline = ContinuousClock.now + .seconds(5)
            while !barrier.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(barrier.isWaiting)
        }
        if mode != "off-page" {
            let index = try #require(model.conversations.firstIndex(where: { $0.id == chatID }))
            // ABA deliberately occurs in one main-actor turn before any durable
            // mutation. Repository-only revocation cannot observe this boundary.
            switch mode {
            case "account-binding-aba", "agent-binding-aba":
                model.conversations[index].agentBinding = .init(accountID: mode == "account-binding-aba" ? "other" : "local",
                    agentID: mode == "agent-binding-aba" ? peer.id : owner.id)
                model.conversations[index].agentBinding = originalChat.agentBinding
            case "legacy-hide-aba":
                model.conversations[index].hiddenAt = Date(timeIntervalSince1970: 200)
                model.conversations[index].hiddenAt = originalChat.hiddenAt
            case "duplicate-aba":
                var duplicate = Conversation(title: "Temporary duplicate")
                duplicate.agentBinding = originalChat.agentBinding
                model.conversations.append(duplicate)
                model.conversations.removeAll { $0.id == duplicate.id }
            case "page-eviction": model.conversations.removeAll { $0.id == chatID }
            case "rename": model.conversations[index].title = "Renamed before saving"
            default: model.conversations[index].messages.append(.init(role: .user, text: "Keep the new message"))
            }
        } else { model.conversations.append(originalChat) }
        let expectedMemory = model.conversations.first { $0.id == chatID }
        if stage == "approval" { await model.resolveGroupApproval(approval, groupID: groupID, approve: true) }
        barrier.open()
        await run.value
        expectNoDifference(barrier.timedOut, false)
        expectNoDifference(model.conversations.first { $0.id == chatID }, expectedMemory)
        let savedChat = try await store.conversation(id: chatID)
        expectNoDifference(savedChat, originalChat)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        let reopenedAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let durable = await reopenedAgents.currentSnapshot()
        var expectedProfiles = profiles
        if success {
            let index = try #require(expectedProfiles.firstIndex { $0.id == owner.id })
            let saved = try #require(durable.agents.first { $0.id == owner.id })
            #expect(saved.notificationSettingsRevision != nil)
            #expect(saved.updatedAt >= startedAt && saved.updatedAt <= Date())
            expectedProfiles[index].notifyOnAgentUpdates = false
            expectedProfiles[index].notificationSettingsRevision = saved.notificationSettingsRevision
            expectedProfiles[index].updatedAt = saved.updatedAt
        } else {
            expectNoDifference(model.agentSidebarVisibility, originalVisibility)
            expectNoDifference(durable.sidebarVisibility, originalVisibility)
        }
        expectNoDifference(durable.agents, expectedProfiles)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, success ? hidden : !hidden)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !success)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
    }

    @Test(arguments: ["group", "direct", "mailbox"],
          [("binding-aba", false), ("binding-aba", true), ("legacy-hide-aba", false), ("legacy-hide-aba", true), ("duplicate-aba", false), ("duplicate-aba", true)])
    func revokedSidebarApprovalRetiresWithoutHumanClick(route: String, mutation: (kind: String, hidden: Bool)) async throws {
        let (kind, hidden) = mutation
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        let originalVisibility = model.agentSidebarVisibility
        await model.registry.register(ManagingAgentProvider { request, execute in
            let fresh = request.messages.last?.text.contains("FRESH_SIDEBAR_REQUEST") == true
            let result = try await execute(.init(id: "sidebar-retirement", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":false,\"hidden_from_sidebar\":\(hidden)}".utf8)))
            expectNoDifference(result.isError, !fresh)
            return "PASS"
        })
        await model.refreshModels()
        var oldApproval: PendingApproval?
        var freshApprovalID: String?
        for fresh in [false, true] {
            let text = fresh ? "FRESH_SIDEBAR_REQUEST" : "STALE_SIDEBAR_REQUEST"
            let run: Task<Void, Never>?
            if route == "group" { run = Task { await model.sendGroupMessage(groupID: groupID, text: text) } }
            else if route == "direct" {
                run = nil
                model.selection = chatID
                model.route = .conversation(chatID)
                await model.refreshModels()
                model.draft = text
                model.send()
            } else {
                run = nil
                #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: text))
            }
            defer { run?.cancel() }
            let approval = try await pending(model, tool: "update_state")
            if fresh {
                freshApprovalID = approval.id
                #expect(approval.id != oldApproval?.id)
                // Delayed clicks on the revoked request must not retire or
                // approve this new request, even in the same origin chat.
                if let oldApproval {
                    await model.resolveGroupApproval(oldApproval, groupID: oldApproval.action.context.conversationID, approve: true)
                    if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: oldApproval.id)) }
                }
                #expect(model.pendingAutoReviewApprovals.contains(approval))
                expectNoDifference(model.agentSidebarVisibility, originalVisibility)
                expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, true)
                if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id)) }
                else { await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true) }
            } else {
                oldApproval = approval
                let index = try #require(model.conversations.firstIndex { $0.id == chatID })
                let original = model.conversations[index]
                if kind == "binding-aba" {
                    model.conversations[index].agentBinding = .init(accountID: "other", agentID: owner.id)
                    model.conversations[index].agentBinding = original.agentBinding
                } else if kind == "legacy-hide-aba" {
                    model.conversations[index].hiddenAt = Date(timeIntervalSince1970: 200)
                    model.conversations[index].hiddenAt = original.hiddenAt
                } else {
                    var duplicate = Conversation(title: "Temporary duplicate")
                    duplicate.agentBinding = original.agentBinding
                    model.conversations.append(duplicate)
                    model.conversations.removeAll { $0.id == duplicate.id }
                }
                let deadline = ContinuousClock.now + .seconds(2)
                while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!model.pendingAutoReviewApprovals.contains(approval))
                if route == "direct" {
                    let card = try #require(model.conversations.first { $0.id == chatID }?.messages.flatMap(\.transcriptCards).first {
                        if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                    })
                    expectNoDifference(card.lifecycle, .cancelled)
                    expectNoDifference(model.directManagementApproval(card: card, conversationID: chatID), nil)
                }
                // Red-baseline cleanup only: free the suspended real waiter
                // after recording the failure instead of waiting five minutes.
                if model.pendingAutoReviewApprovals.contains(approval) {
                    await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: false)
                }
            }
            await run?.value
            if route == "mailbox" { try await waitForMailbox(model) }
            if route == "direct" {
                for _ in 0..<1_000 {
                    if !model.running.contains(chatID) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!model.running.contains(chatID))
            }
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            expectNoDifference(model.hiddenConversations.contains { $0.id == chatID }, fresh ? hidden : !hidden)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !fresh)
            expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
            if !fresh, route == "direct" {
                let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
                let saved = try #require(try await store.conversation(id: chatID))
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                })
                expectNoDifference(card.lifecycle, .cancelled)
            }
        }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, hidden)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, false)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        if route == "direct" {
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: chatID))
            for text in ["STALE_SIDEBAR_REQUEST", "FRESH_SIDEBAR_REQUEST"] {
                expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == text }.count, 1)
            }
            let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                if case .autoReview(let value) = $0.payload { return value.reviewID == freshApprovalID }; return false
            })
            expectNoDifference(card.lifecycle, .approved)
        }
    }

    @Test(arguments: ["sidebar-same", "sidebar-aba", "notification-aba", "unchanged-notification", "peer"],
          [("group", false), ("group", true), ("direct", false), ("direct", true), ("mailbox", false), ("mailbox", true)])
    func manualSettingsChangesRetireSidebarApproval(kind: String, destination: (route: String, hidden: Bool)) async throws {
        let (route, hidden) = destination
        let revokes = ["sidebar-same", "sidebar-aba", "notification-aba"].contains(kind)
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        let peerChatID = try #require(await model.addConversation(agentID: peer.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        let initialVisibility = model.agentSidebarVisibility.first { $0.conversationID == chatID }
        await model.registry.register(ManagingAgentProvider { request, execute in
            let fresh = request.messages.last?.text.contains("FRESH_MANUAL_SETTINGS_REQUEST") == true
            let result = try await execute(.init(id: "sidebar-manual-settings", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":false,\"hidden_from_sidebar\":\(hidden)}".utf8)))
            expectNoDifference(result.isError, !fresh && revokes)
            return "PASS"
        })
        var oldApproval: PendingApproval?
        var freshApprovalID: String?
        for fresh in [false, true] {
            let text = fresh ? "FRESH_MANUAL_SETTINGS_REQUEST" : "ORIGINAL_MANUAL_SETTINGS_REQUEST"
            let run: Task<Void, Never>?
            if route == "group" { run = Task { await model.sendGroupMessage(groupID: groupID, text: text) } }
            else if route == "direct" {
                run = nil
                model.selection = chatID; model.route = .conversation(chatID)
                await model.refreshModels()
                model.draft = text; model.send()
            } else {
                run = nil
                #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: text))
            }
            defer { run?.cancel() }
            let approval = try await pending(model, tool: "update_state")
            if !fresh {
                oldApproval = approval
                switch kind {
                case "sidebar-same":
                    #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: !hidden))
                case "sidebar-aba":
                    #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: hidden))
                    #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: !hidden))
                case "notification-aba":
                    for enabled in [false, true] {
                        var profile = try #require(model.agents.first { $0.id == owner.id })
                        profile.notifyOnAgentUpdates = enabled
                        #expect(await model.updateAgent(profile))
                    }
                case "unchanged-notification":
                    var profile = try #require(model.agents.first { $0.id == owner.id })
                    profile.unreadCount = 7
                    #expect(await model.updateAgent(profile))
                    expectNoDifference(model.agents.first { $0.id == owner.id }?.notificationSettingsRevision, profile.notificationSettingsRevision)
                default:
                    var profile = try #require(model.agents.first { $0.id == peer.id })
                    profile.notifyOnAgentUpdates = false
                    #expect(await model.updateAgent(profile))
                    #expect(await model.saveBoundConversationVisibility(id: peerChatID, hidden: true))
                }
                if kind.hasPrefix("sidebar-") {
                    let manual = try #require(model.agentSidebarVisibility.first { $0.conversationID == chatID })
                    expectNoDifference(manual.hidden, !hidden)
                    #expect(manual.revision != initialVisibility?.revision)
                }
                if revokes {
                    let deadline = ContinuousClock.now + .seconds(2)
                    while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(!model.pendingAutoReviewApprovals.contains(approval))
                    // Only the failing baseline needs this cleanup to release
                    // its real waiter after recording the missing retirement.
                    if model.pendingAutoReviewApprovals.contains(approval) {
                        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: false)
                    }
                } else { #expect(model.pendingAutoReviewApprovals.contains(approval)) }
            } else {
                freshApprovalID = approval.id
                #expect(approval.id != oldApproval?.id)
                if let oldApproval {
                    await model.resolveGroupApproval(oldApproval, groupID: oldApproval.action.context.conversationID, approve: true)
                    if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: oldApproval.id)) }
                }
                #expect(model.pendingAutoReviewApprovals.contains(approval))
            }
            if fresh || !revokes {
                if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id)) }
                else { await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true) }
            }
            await run?.value
            if route == "mailbox" { try await waitForMailbox(model) }
            if route == "direct" {
                for _ in 0..<1_000 {
                    if !model.running.contains(chatID) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!model.running.contains(chatID))
                let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
                let saved = try #require(try await store.conversation(id: chatID))
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                })
                expectNoDifference(card.lifecycle, !fresh && revokes ? .cancelled : .approved)
            }
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            expectNoDifference(model.hiddenConversations.contains { $0.id == chatID }, fresh || !revokes ? hidden : !hidden)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !fresh && revokes)
        }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, hidden)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, false)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, kind != "peer")
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.instructions, peer.instructions)
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == peerChatID }, kind == "peer")
        if route == "direct" {
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: chatID))
            for text in ["ORIGINAL_MANUAL_SETTINGS_REQUEST", "FRESH_MANUAL_SETTINGS_REQUEST"] {
                expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == text }.count, 1)
            }
            #expect(saved.messages.flatMap(\.transcriptCards).contains {
                if case .autoReview(let value) = $0.payload { return value.reviewID == freshApprovalID && $0.lifecycle == .approved }; return false
            })
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)],
          [(false, false), (false, true), (true, false), (true, true)])
    func committedSidebarApprovalSurvivesOwnSnapshot(commit: (quotaFailure: Bool, originMutation: Bool),
                                                    change: (hidden: Bool, notifications: Bool)) async throws {
        let (quotaFailure, originMutation) = commit
        let (hidden, notifications) = change
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-sidebar-own-snapshot-\(UUID())")
        let barrier = AgentSettingsCommitBarrier(root: root)
        defer { barrier.open(); try? FileManager.default.removeItem(at: root) }
        let (_, model, _, owner, peer) = try await fixture(root: root, quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        await model.registry.register(ManagingAgentProvider { _, execute in
            let notification = notifications ? "\"notify_on_updates\":false," : ""
            let result = try await execute(.init(id: "sidebar-own-snapshot", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\(notification)\"hidden_from_sidebar\":\(hidden)}".utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        model.selection = chatID; model.route = .conversation(chatID)
        await model.refreshModels()
        model.draft = "COMMIT_OWN_SETTINGS_SNAPSHOT"; model.send()
        let approval = try await pending(model, tool: "update_state")
        barrier.arm(conversationID: chatID, hidden: hidden, fail: quotaFailure)
        model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
        let deadline = ContinuousClock.now + .seconds(5)
        while !barrier.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(barrier.isWaiting)
        // The real settings save has completed, while the real committer is
        // still suspended in quota bookkeeping with its review lease alive.
        #expect(model.running.contains(chatID))
        // Observe the real seeded state stream. Reloading the whole workspace
        // would itself wait for this deliberately held quota actor (MCP save).
        let projectionDeadline = ContinuousClock.now + .seconds(2)
        while (model.hiddenConversations.contains { $0.id == chatID } != hidden
               || model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates != !notifications),
              ContinuousClock.now < projectionDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        expectNoDifference(model.hiddenConversations.contains { $0.id == chatID }, hidden)
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !notifications)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        if originMutation {
            let index = try #require(model.conversations.firstIndex { $0.id == chatID })
            let binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = .init(accountID: "other", agentID: owner.id)
            model.conversations[index].agentBinding = binding
        }
        barrier.open()
        for _ in 0..<1_000 {
            if !model.running.contains(chatID) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.running.contains(chatID))
        expectNoDifference(barrier.timedOut, false)
        expectNoDifference(barrier.injectedCount, 1)
        if quotaFailure { #expect(model.errorMessage != nil) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: chatID))
        let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
        })
        expectNoDifference(card.lifecycle, .approved)
        expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == "COMMIT_OWN_SETTINGS_SNAPSHOT" }.count, 1)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, hidden)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !notifications)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func revokedSidebarApprovalPreservesOtherApprovalInSameRun() async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        await model.registry.register(ManagingAgentProvider { _, execute in
            // Catch the revoked call independently: a throwing async-let tuple
            // would itself cancel its sibling, hiding the host's exact-ID fence.
            @Sendable func sidebarWasRejected(_ execute: @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async -> Bool {
                do {
                    return try await execute(.init(id: "retire-sidebar-only", name: "update_state",
                        argumentsJSON: Data(#"{"target":"settings","action":"set","hidden_from_sidebar":true}"#.utf8))).isError
                } catch { return true }
            }
            async let sidebar = sidebarWasRejected(execute)
            async let notifications = execute(.init(id: "keep-notification-review", name: "update_state",
                argumentsJSON: Data(#"{"target":"settings","action":"set","notify_on_updates":false}"#.utf8)))
            let results = try await (sidebar, notifications)
            #expect(results.0)
            #expect(!results.1.isError)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Review sidebar and notification changes separately") }
        defer { run.cancel() }
        for _ in 0..<1_000 {
            if model.pendingAutoReviewApprovals.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let sidebar = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["agentSidebarConversationID"] == chatID.uuidString })
        let notifications = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["agentSidebarConversationID"] == nil })
        expectNoDifference(sidebar.fence, notifications.fence)
        let index = try #require(model.conversations.firstIndex { $0.id == chatID })
        let binding = model.conversations[index].agentBinding
        model.conversations[index].agentBinding = nil
        model.conversations[index].agentBinding = binding
        let deadline = ContinuousClock.now + .seconds(2)
        while model.pendingAutoReviewApprovals.contains(sidebar), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.pendingAutoReviewApprovals.contains(sidebar))
        #expect(model.pendingAutoReviewApprovals.contains(notifications))
        if model.pendingAutoReviewApprovals.contains(sidebar) {
            await model.resolveGroupApproval(sidebar, groupID: groupID, approve: false)
        }
        await model.resolveGroupApproval(notifications, groupID: groupID, approve: true)
        await run.value
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        expectNoDifference(model.agentSidebarVisibility, [])
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        let saved = await reopened.profile(id: owner.id)
        expectNoDifference(saved?.notifyOnAgentUpdates, false)
        for _ in 0..<1_000 {
            if model.agents.first(where: { $0.id == owner.id })?.notifyOnAgentUpdates == false { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, false)
        expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
    }

    @Test(arguments: [false, true], [false, true])
    func revokedSettingsApprovalCannotReappearAfterCardSave(hidden: Bool, notificationOnly: Bool) async throws {
        let (root, model, _, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        if notificationOnly {
            var profile = try #require(model.agents.first { $0.id == owner.id })
            profile.notifyOnAgentUpdates = !hidden
            #expect(await model.updateAgent(profile))
        }
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        if !hidden && !notificationOnly { #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true)) }
        let originalVisibility = model.agentSidebarVisibility
        await model.registry.register(ManagingAgentProvider { _, execute in
            let fields = notificationOnly ? "\"notify_on_updates\":\(hidden)" : "\"notify_on_updates\":false,\"hidden_from_sidebar\":\(hidden)"
            let result = try await execute(.init(id: "sidebar-card-save-race", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\(fields)}".utf8)))
            #expect(result.isError)
            return "PASS"
        })
        model.selection = chatID
        model.route = .conversation(chatID)
        await model.refreshModels()
        let hold = try SidebarApprovalWriteHold(databaseURL: root.appending(path: "conversations.sqlite3"))
        defer { hold.close() }
        let subscription = model.$pendingAutoReviewApprovals.sink { requests in
            guard requests.contains(where: { $0.action.context.conversationID == chatID && $0.action.context.metadata["agentStateTarget"] == "settings" }) else { return }
            do { try hold.hold() } catch { Issue.record(error) }
        }
        defer { subscription.cancel() }
        model.draft = "Change your settings"
        model.send()
        let approval = try await pending(model, tool: "update_state")
        try #require(hold.isHolding)
        #expect(try !hold.containsReview(approval.id))
        let index = try #require(model.conversations.firstIndex { $0.id == chatID })
        if notificationOnly {
            for enabled in [hidden, !hidden] {
                var profile = try #require(model.agents.first { $0.id == owner.id })
                profile.notifyOnAgentUpdates = enabled
                #expect(await model.updateAgent(profile))
            }
        } else {
            let binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = nil
            model.conversations[index].agentBinding = binding
        }
        #expect(!model.pendingAutoReviewApprovals.contains(approval))
        let card = try #require(model.conversations[index].messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
        })
        expectNoDifference(card.lifecycle, .cancelled)
        expectNoDifference(model.directManagementApproval(card: card, conversationID: chatID), nil)
        hold.release()
        if model.pendingAutoReviewApprovals.contains(approval) {
            await model.resolveGroupApproval(approval, groupID: chatID, approve: false)
        }
        for _ in 0..<1_000 {
            if !model.running.contains(chatID) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.running.contains(chatID) && model.pendingAutoReviewApprovals.isEmpty)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: chatID))
        let persistedCard = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
        })
        expectNoDifference(persistedCard.lifecycle, .cancelled)
        expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == "Change your settings" }.count, 1)
        expectNoDifference(model.agentSidebarVisibility, originalVisibility)
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, notificationOnly ? !hidden : true)
        expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let durable = await service.currentSnapshot()
        expectNoDifference(durable.sidebarVisibility, originalVisibility)
        expectNoDifference(durable.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, notificationOnly ? !hidden : true)
    }

    @Test(arguments: ["direct", "mailbox"])
    func sidebarSettingsAllowFreshApprovalAfterRejection(route: String) async throws {
        let (root, model, _, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        await model.registry.register(ManagingAgentProvider { request, execute in
            let result = try await execute(.init(id: "sidebar-route", name: "update_state",
                argumentsJSON: Data(#"{"target":"settings","action":"set","notify_on_updates":false,"hidden_from_sidebar":true}"#.utf8)))
            expectNoDifference(result.isError, request.messages.last?.text.contains("APPROVE_SIDEBAR_SETTING") != true)
            return "PASS"
        })
        await model.refreshModels()
        for approve in [false, true] {
            let text = approve ? "APPROVE_SIDEBAR_SETTING" : "DECLINE_SIDEBAR_SETTING"
            if route == "direct" {
                expectNoDifference(model.selection, chatID)
                model.draft = text
                model.send()
            } else {
                #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: text))
            }
            let approval = try await pending(model, tool: "update_state")
            expectNoDifference(approval.action.target, .resource(kind: "agent", identifier: owner.id.uuidString))
            expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], chatID.uuidString)
            expectNoDifference(model.agentSidebarVisibility, [])
            expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, true)
            if route == "direct" {
                model.handleTranscriptCardIntent(approve ? .approveReview(reviewID: approval.id) : .rejectReview(reviewID: approval.id))
                for _ in 0..<1_000 {
                    if !model.running.contains(chatID) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!model.running.contains(chatID))
            } else {
                await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: approve)
                try await waitForMailbox(model)
            }
            expectNoDifference(model.hiddenConversations.contains { $0.id == chatID }, approve)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !approve)
            expectNoDifference(model.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
            #expect(model.pendingAutoReviewApprovals.isEmpty)
        }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.agentSidebarVisibility, model.agentSidebarVisibility)
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, true)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, false)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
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

    @Test(arguments: ["account-aba", "agent-aba", "rename", "peer-aba", "duplicate-aba"],
          [("before-tool", false), ("before-tool", true), ("approval", false), ("approval", true), ("quota", false), ("quota", true)])
    func directNotificationSettingsKeepOriginalOrigin(mode: String, timing: (stage: String, enabled: Bool)) async throws {
        let (stage, enabled) = timing
        let revoked = mode == "account-aba" || mode == "agent-aba"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-settings-origin-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root)
        let gate = ManagementSettingsCallGate()
        defer { barrier.open(); Task { await gate.open() }; try? FileManager.default.removeItem(at: root) }
        let (_, model, _, owner, peer) = try await fixture(root: root, quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        var initial = try #require(model.agents.first { $0.id == owner.id })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        let peerChatID = try #require(await model.addConversation(agentID: peer.id))
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let originalPeer = await service.profile(id: peer.id)
        await model.registry.register(ManagingAgentProvider { request, execute in
            let fresh = request.messages.last?.text.contains("FRESH_ORIGIN_SETTINGS_REQUEST") == true
            if !fresh && stage == "before-tool" { await gate.hold() }
            do {
                let result = try await execute(.init(id: "notification-origin", name: "update_state",
                    argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                await gate.recordFailure(result.isError)
                return "PASS"
            } catch {
                await gate.recordFailure(true)
                throw error
            }
        })
        var oldApproval: PendingApproval?
        for fresh in [false, true] {
            model.selection = chatID; model.route = .conversation(chatID)
            await model.refreshModels()
            model.draft = fresh ? "FRESH_ORIGIN_SETTINGS_REQUEST" : "ORIGINAL_ORIGIN_SETTINGS_REQUEST"
            model.send()
            var approval: PendingApproval?
            if !fresh && stage == "before-tool" {
                let deadline = ContinuousClock.now + .seconds(5)
                while await !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                try #require(await gate.isWaiting)
                #expect(model.pendingAutoReviewApprovals.isEmpty)
            } else { approval = try await pending(model, tool: "update_state") }
            if fresh {
                let current = try #require(approval)
                #expect(current.id != oldApproval?.id)
                if let oldApproval { model.handleTranscriptCardIntent(.approveReview(reviewID: oldApproval.id)) }
                #expect(model.pendingAutoReviewApprovals.contains(current))
                model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
            } else {
                oldApproval = approval
                if stage == "quota" {
                    let current = try #require(approval)
                    barrier.arm(agentID: owner.id)
                    model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !barrier.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                    try #require(barrier.isWaiting)
                }
                let index = try #require(model.conversations.firstIndex { $0.id == chatID })
                let binding = model.conversations[index].agentBinding
                switch mode {
                case "account-aba", "agent-aba":
                    model.conversations[index].agentBinding = .init(accountID: mode == "account-aba" ? "other" : "local",
                        agentID: mode == "agent-aba" ? peer.id : owner.id)
                    model.conversations[index].agentBinding = binding
                case "peer-aba":
                    let peerIndex = try #require(model.conversations.firstIndex { $0.id == peerChatID })
                    let peerBinding = model.conversations[peerIndex].agentBinding
                    model.conversations[peerIndex].agentBinding = .init(accountID: "other", agentID: peer.id)
                    model.conversations[peerIndex].agentBinding = peerBinding
                case "duplicate-aba":
                    var duplicate = Conversation(title: "Temporary duplicate")
                    duplicate.agentBinding = binding
                    model.conversations.append(duplicate)
                    model.conversations.removeAll { $0.id == duplicate.id }
                default: model.renameConversation(id: chatID, title: "Rename during settings request")
                }
                await gate.open()
                if stage == "before-tool" {
                    if revoked {
                        let deadline = ContinuousClock.now + .seconds(2)
                        while model.running.contains(chatID), model.pendingAutoReviewApprovals.isEmpty, ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        #expect(model.pendingAutoReviewApprovals.isEmpty)
                        approval = model.pendingAutoReviewApprovals.first
                    } else { approval = try await pending(model, tool: "update_state") }
                    oldApproval = approval
                }
                if stage == "approval", revoked, let approval {
                    let deadline = ContinuousClock.now + .seconds(2)
                    while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(!model.pendingAutoReviewApprovals.contains(approval))
                }
                // A failing baseline may still expose the stale request.
                // Approve it after recording the failure to test the real save
                // fence too, and release the waiter without a five-minute wait.
                if stage != "quota", let approval, model.pendingAutoReviewApprovals.contains(approval) {
                    model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
                }
            }
            barrier.open()
            for _ in 0..<1_000 {
                if !model.running.contains(chatID) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!model.running.contains(chatID) && model.pendingAutoReviewApprovals.isEmpty)
            let failures = await gate.failures
            expectNoDifference(failures, fresh ? [revoked, false] : [revoked])
            expectNoDifference(barrier.timedOut, false)
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: chatID))
            expectNoDifference(saved.agentBinding, .init(accountID: "local", agentID: owner.id))
            if mode == "rename" { expectNoDifference(saved.title, "Rename during settings request") }
            if let approval {
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                })
                // Approved records the human decision; the commit can still
                // be cancelled while awaiting quota. An unclicked stale card
                // is cancelled instead.
                expectNoDifference(card.lifecycle, !fresh && revoked && stage == "approval" ? .cancelled : .approved)
            }
            let durable = try AgentService(storeURL: root.appending(path: "agents.json"))
            let ownerProfile = try #require(await durable.profile(id: owner.id))
            expectNoDifference(ownerProfile.notifyOnAgentUpdates, !fresh && revoked ? !enabled : enabled)
            expectNoDifference(ownerProfile.instructions, owner.instructions)
            let other = await durable.profile(id: peer.id)
            expectNoDifference(other, originalPeer)
            let snapshot = await durable.currentSnapshot()
            expectNoDifference(snapshot.sidebarVisibility, [])
        }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: chatID))
        for text in ["ORIGINAL_ORIGIN_SETTINGS_REQUEST", "FRESH_ORIGIN_SETTINGS_REQUEST"] {
            expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == text }.count, 1)
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: [("peer", "origin-aba"), ("peer", "recipient-aba"), ("peer", "rename"),
                      ("group", "origin-aba"), ("group", "recipient-aba"), ("group", "rename")],
          [("before-tool", false), ("before-tool", true), ("approval", false), ("approval", true), ("quota", false), ("quota", true)])
    func delegatedNotificationSettingsKeepOriginalOrigin(destination: (route: String, mutation: String),
                                                         timing: (stage: String, enabled: Bool)) async throws {
        let (route, mutation) = destination, (stage, enabled) = timing
        let revoked = mutation == "origin-aba"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-delegated-settings-origin-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root)
        let gate = ManagementSettingsCallGate()
        defer { barrier.open(); Task { await gate.open() }; try? FileManager.default.removeItem(at: root) }
        let (_, model, groupID, owner, peer) = try await fixture(root: root, quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        var initial = try #require(model.agents.first { $0.id == peer.id })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        if route == "group" { await model.updateGroupMembers(groupID: groupID, memberIDs: [owner.id, peer.id]) }
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        let peerChatID = try #require(await model.addConversation(agentID: peer.id))
        let initialService = try AgentService(storeURL: root.appending(path: "agents.json"))
        let originalOwner = await initialService.profile(id: owner.id)
        let taskPrefix = "Change your own notification preference: "
        await model.registry.register(ManagingAgentProvider { request, execute in
            let isPeer = request.messages.first?.text.contains("DESIGNER_PRIVATE_PERSONA") == true
            let fresh = request.messages.contains { $0.text.contains("FRESH_DELEGATED_SETTINGS_REQUEST") }
            if isPeer {
                if !fresh && stage == "before-tool" { await gate.hold() }
                do {
                    let result = try await execute(.init(id: "delegated-notification", name: "update_state",
                        argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                    await gate.recordFailure(result.isError)
                    return "PASS"
                } catch { await gate.recordFailure(true); throw error }
            }
            if request.messages.last?.text.hasPrefix("Incoming peer message") == true { return "PASS" }
            let message = taskPrefix + (fresh ? "FRESH_DELEGATED_SETTINGS_REQUEST" : "ORIGINAL_DELEGATED_SETTINGS_REQUEST")
            let result = try await execute(.init(id: "delegate-settings", name: "SendToAgent",
                argumentsJSON: JSONEncoder().encode(["recipientID": (route == "group" ? groupID : peer.id).uuidString,
                    "message": message])))
            #expect(!result.isError)
            return "PASS"
        })
        var oldApproval: PendingApproval?
        for fresh in [false, true] {
            model.selection = chatID; model.route = .conversation(chatID)
            await model.refreshModels()
            model.draft = fresh ? "FRESH_DELEGATED_SETTINGS_REQUEST" : "ORIGINAL_DELEGATED_SETTINGS_REQUEST"
            model.send()
            let delegation = try await pending(model, tool: "SendToAgent")
            model.handleTranscriptCardIntent(.approveReview(reviewID: delegation.id))
            var approval: PendingApproval?
            if !fresh && stage == "before-tool" {
                let deadline = ContinuousClock.now + .seconds(5)
                while await !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                try #require(await gate.isWaiting)
                #expect(model.pendingAutoReviewApprovals.isEmpty)
            } else { approval = try await pending(model, tool: "update_state") }
            if fresh {
                let current = try #require(approval)
                #expect(current.id != oldApproval?.id)
                if let oldApproval { model.handleTranscriptCardIntent(.approveReview(reviewID: oldApproval.id)) }
                #expect(model.pendingAutoReviewApprovals.contains(current))
                model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
            } else {
                oldApproval = approval
                if stage == "quota" {
                    let current = try #require(approval)
                    barrier.arm(agentID: peer.id)
                    model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !barrier.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                    try #require(barrier.isWaiting)
                }
                let index = try #require(model.conversations.firstIndex { $0.id == (revoked ? chatID : peerChatID) })
                let binding = model.conversations[index].agentBinding
                if mutation == "rename" { model.renameConversation(id: chatID, title: "Rename during delegated settings") }
                else {
                    model.conversations[index].agentBinding = nil
                    model.conversations[index].agentBinding = binding
                }
                await gate.open()
                if stage == "before-tool" {
                    if revoked {
                        let deadline = ContinuousClock.now + .seconds(2)
                        while model.running.contains(chatID), model.pendingAutoReviewApprovals.isEmpty, ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        #expect(model.pendingAutoReviewApprovals.isEmpty)
                        approval = model.pendingAutoReviewApprovals.first
                    } else { approval = try await pending(model, tool: "update_state") }
                    oldApproval = approval
                }
                if stage == "approval", revoked, let approval {
                    let deadline = ContinuousClock.now + .seconds(2)
                    while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(!model.pendingAutoReviewApprovals.contains(approval))
                }
                if stage != "quota", let approval, model.pendingAutoReviewApprovals.contains(approval) {
                    model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
                }
            }
            barrier.open()
            for _ in 0..<1_000 {
                if !model.running.contains(chatID) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!model.running.contains(chatID) && !model.runningGroups.contains(groupID))
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            let failures = await gate.failures
            expectNoDifference(failures, fresh ? [revoked, false] : [revoked])
            expectNoDifference(barrier.timedOut, false)
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: chatID))
            expectNoDifference(saved.agentBinding, .init(accountID: "local", agentID: owner.id))
            if let approval {
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                })
                expectNoDifference(card.lifecycle, !fresh && revoked && stage == "approval" ? .cancelled : .approved)
            }
            let durable = try AgentService(storeURL: root.appending(path: "agents.json"))
            let savedPeer = try #require(await durable.profile(id: peer.id))
            expectNoDifference(savedPeer.notifyOnAgentUpdates, !fresh && revoked ? !enabled : enabled)
            expectNoDifference(savedPeer.instructions, peer.instructions)
            let savedOwner = await durable.profile(id: owner.id)
            expectNoDifference(savedOwner, originalOwner)
            let snapshot = await durable.currentSnapshot()
            expectNoDifference(snapshot.sidebarVisibility, [])
        }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: chatID))
        for marker in ["ORIGINAL_DELEGATED_SETTINGS_REQUEST", "FRESH_DELEGATED_SETTINGS_REQUEST"] {
            expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == marker }.count, 1)
            if route == "group" {
                expectNoDifference(model.groupMessages[groupID, default: []].filter { $0.senderID == owner.id && $0.text == taskPrefix + marker }.count, 1)
            } else {
                expectNoDifference(model.agentMessages.filter { $0.senderID == owner.id && $0.recipientID == peer.id && $0.text == taskPrefix + marker }.count, 1)
            }
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: ["preference-aba", "same-value", "sidebar", "peer"],
          [("group", false), ("group", true), ("direct", false), ("direct", true), ("mailbox", false), ("mailbox", true)])
    func notificationApprovalTracksManualPreference(kind: String, destination: (route: String, enabled: Bool)) async throws {
        let (route, enabled) = destination
        let revokes = kind == "preference-aba"
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        var initial = try #require(model.agents.first { $0.id == owner.id })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        let peerChatID = try #require(await model.addConversation(agentID: peer.id))
        let initialRevision = try #require(model.agents.first { $0.id == owner.id }).notificationSettingsRevision
        await model.registry.register(ManagingAgentProvider { request, execute in
            let fresh = request.messages.last?.text.contains("FRESH_NOTIFICATION_REQUEST") == true
            let result = try await execute(.init(id: "notification-retirement", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
            expectNoDifference(result.isError, !fresh && revokes)
            return "PASS"
        })
        var oldApproval: PendingApproval?
        for fresh in [false, true] {
            let text = fresh ? "FRESH_NOTIFICATION_REQUEST" : "ORIGINAL_NOTIFICATION_REQUEST"
            let run: Task<Void, Never>?
            if route == "group" { run = Task { await model.sendGroupMessage(groupID: groupID, text: text) } }
            else if route == "direct" {
                run = nil
                model.selection = chatID; model.route = .conversation(chatID)
                await model.refreshModels()
                model.draft = text; model.send()
            } else {
                run = nil
                #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: text))
            }
            defer { run?.cancel() }
            let approval = try await pending(model, tool: "update_state")
            expectNoDifference(approval.action.context.metadata["agentStateTarget"], "settings")
            expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], nil)
            if !fresh {
                oldApproval = approval
                switch kind {
                case "preference-aba":
                    for value in [enabled, !enabled] {
                        var profile = try #require(model.agents.first { $0.id == owner.id })
                        profile.notifyOnAgentUpdates = value
                        #expect(await model.updateAgent(profile))
                    }
                    #expect(model.agents.first { $0.id == owner.id }?.notificationSettingsRevision != initialRevision)
                case "same-value":
                    var profile = try #require(model.agents.first { $0.id == owner.id })
                    profile.unreadCount = 7
                    #expect(await model.updateAgent(profile))
                    expectNoDifference(model.agents.first { $0.id == owner.id }?.notificationSettingsRevision, initialRevision)
                case "sidebar":
                    #expect(await model.saveBoundConversationVisibility(id: chatID, hidden: true))
                    expectNoDifference(model.agents.first { $0.id == owner.id }?.notificationSettingsRevision, initialRevision)
                    // Hiding navigates away. Reopen the exact history before
                    // clicking its native card; selection is part of routing.
                    if route == "direct" { model.selection = chatID; model.route = .conversation(chatID) }
                default:
                    var profile = try #require(model.agents.first { $0.id == peer.id })
                    profile.notifyOnAgentUpdates = false
                    #expect(await model.updateAgent(profile))
                    #expect(await model.saveBoundConversationVisibility(id: peerChatID, hidden: true))
                }
                if revokes {
                    let deadline = ContinuousClock.now + .seconds(2)
                    while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    #expect(!model.pendingAutoReviewApprovals.contains(approval))
                    // Failing-baseline cleanup only, after recording the dead
                    // pending request. A passing run must retire it itself.
                    if model.pendingAutoReviewApprovals.contains(approval) {
                        await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: false)
                    }
                } else { #expect(model.pendingAutoReviewApprovals.contains(approval)) }
            } else {
                #expect(approval.id != oldApproval?.id)
                if let oldApproval {
                    await model.resolveGroupApproval(oldApproval, groupID: oldApproval.action.context.conversationID, approve: true)
                    if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: oldApproval.id)) }
                }
                #expect(model.pendingAutoReviewApprovals.contains(approval))
            }
            if fresh || !revokes {
                if route == "direct" { model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id)) }
                else { await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true) }
            }
            await run?.value
            if route == "mailbox" { try await waitForMailbox(model) }
            if route == "direct" {
                for _ in 0..<1_000 {
                    if !model.running.contains(chatID) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                #expect(!model.running.contains(chatID))
                let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
                let saved = try #require(try await store.conversation(id: chatID))
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                })
                expectNoDifference(card.lifecycle, !fresh && revokes ? .cancelled : .approved)
            }
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !fresh && revokes ? !enabled : enabled)
        }
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, enabled)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.instructions, peer.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, kind != "peer")
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == chatID }, kind == "sidebar")
        expectNoDifference(reopened.hiddenConversations.contains { $0.id == peerChatID }, kind == "peer")
        if route == "direct" {
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: chatID))
            for text in ["ORIGINAL_NOTIFICATION_REQUEST", "FRESH_NOTIFICATION_REQUEST"] {
                expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == text }.count, 1)
            }
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func notificationRevocationPreservesProfileApprovalInSameRun() async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let originalService = try AgentService(storeURL: root.appending(path: "agents.json"))
        let originalPeer = try #require(await originalService.profile(id: peer.id))
        await model.registry.register(ManagingAgentProvider { _, execute in
            @Sendable func notificationWasRejected(_ execute: @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async -> Bool {
                do {
                    return try await execute(.init(id: "retire-notification-only", name: "update_state",
                        argumentsJSON: Data(#"{"target":"settings","action":"set","notify_on_updates":false}"#.utf8))).isError
                } catch { return true }
            }
            async let notifications = notificationWasRejected(execute)
            async let profile = execute(.init(id: "keep-profile-review", name: "update_state",
                argumentsJSON: Data(#"{"target":"profile","action":"set","name":"Approved profile name"}"#.utf8)))
            let results = try await (notifications, profile)
            #expect(results.0)
            #expect(!results.1.isError)
            return "PASS"
        })
        let run = Task { await model.sendGroupMessage(groupID: groupID, text: "Review notification and profile changes separately") }
        defer { run.cancel() }
        for _ in 0..<1_000 {
            if model.pendingAutoReviewApprovals.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let notification = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["agentStateTarget"] == "settings" })
        let profile = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["agentStateTarget"] == nil })
        expectNoDifference(notification.fence, profile.fence)
        for value in [false, true] {
            var changed = try #require(model.agents.first { $0.id == owner.id })
            changed.notifyOnAgentUpdates = value
            #expect(await model.updateAgent(changed))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while model.pendingAutoReviewApprovals.contains(notification), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.pendingAutoReviewApprovals.contains(notification))
        #expect(model.pendingAutoReviewApprovals.contains(profile))
        if model.pendingAutoReviewApprovals.contains(notification) {
            await model.resolveGroupApproval(notification, groupID: groupID, approve: false)
        }
        await model.resolveGroupApproval(profile, groupID: groupID, approve: true)
        await run.value
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let saved = try #require(await service.profile(id: owner.id))
        expectNoDifference(saved.name, "Approved profile name")
        expectNoDifference(saved.notifyOnAgentUpdates, true)
        expectNoDifference(saved.instructions, owner.instructions)
        let other = await service.profile(id: peer.id)
        expectNoDifference(other, originalPeer)
    }

    @Test(arguments: ["group", "mailbox"], ["missing", "duplicate"])
    func notificationApprovalRespectsOriginHistoryRouting(route: String, history: String) async throws {
        let (root, model, groupID, owner, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        if history == "duplicate" {
            let first = try #require(await model.addConversation(agentID: owner.id))
            #expect(await model.addConversation(agentID: owner.id) != nil)
            #expect(await model.saveBoundConversationVisibility(id: first, hidden: true))
        }
        expectNoDifference(model.conversations.filter { $0.agentBinding?.agentID == owner.id }.count, history == "duplicate" ? 2 : 0)
        let visibility = model.agentSidebarVisibility
        let admitted = route != "mailbox" || history != "duplicate"
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            let result = try await execute(.init(id: "notification-without-unique-chat", name: "update_state",
                argumentsJSON: Data(#"{"target":"settings","action":"set","notify_on_updates":false}"#.utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        let run: Task<Void, Never>?
        if route == "group" { run = Task { await model.sendGroupMessage(groupID: groupID, text: "Mute your own notifications") } }
        else {
            run = nil
            #expect(await model.sendAgentMessage(senderID: peer.id, recipientID: owner.id, text: "Mute your own notifications"))
        }
        defer { run?.cancel() }
        if admitted {
            let approval = try await pending(model, tool: "update_state")
            expectNoDifference(approval.action.context.metadata["agentSidebarConversationID"], nil)
            await model.resolveGroupApproval(approval, groupID: approval.action.context.conversationID, approve: true)
        }
        await run?.value
        if route == "mailbox" { try await waitForMailbox(model) }
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        let requests = await probe.requests
        expectNoDifference(requests.isEmpty, !admitted)
        if !admitted {
            let incoming = try #require(model.agentMessages.first {
                $0.senderID == peer.id && $0.recipientID == owner.id && $0.text == "Mute your own notifications"
            })
            expectNoDifference(incoming.delivery?.state, .failed)
        }
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let saved = await service.currentSnapshot()
        expectNoDifference(saved.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, !admitted)
        expectNoDifference(saved.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(saved.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        expectNoDifference(saved.sidebarVisibility, visibility)
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], [false, true])
    func committedNotificationApprovalSurvivesOwnSnapshot(commit: (quotaFailure: Bool, originMutation: Bool),
                                                         enabled: Bool) async throws {
        let (quotaFailure, originMutation) = commit
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-notification-own-snapshot-\(UUID())")
        let barrier = AgentSettingsCommitBarrier(root: root)
        defer { barrier.open(); try? FileManager.default.removeItem(at: root) }
        let (_, model, _, owner, peer) = try await fixture(root: root, quotaFaultInjector: { try barrier.inject($0) })
        await model.bootstrap()
        var initial = try #require(model.agents.first { $0.id == owner.id })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        let visibility = model.agentSidebarVisibility
        await model.registry.register(ManagingAgentProvider { _, execute in
            let result = try await execute(.init(id: "notification-own-snapshot", name: "update_state",
                argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
            #expect(!result.isError)
            return "PASS"
        })
        model.selection = chatID; model.route = .conversation(chatID)
        await model.refreshModels()
        model.draft = "COMMIT_OWN_NOTIFICATION_SNAPSHOT"; model.send()
        let approval = try await pending(model, tool: "update_state")
        barrier.arm(agentID: owner.id, enabled: enabled, fail: quotaFailure)
        model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
        let deadline = ContinuousClock.now + .seconds(5)
        while !barrier.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(barrier.isWaiting)
        #expect(model.running.contains(chatID))
        let projectionDeadline = ContinuousClock.now + .seconds(2)
        while model.agents.first(where: { $0.id == owner.id })?.notifyOnAgentUpdates != enabled,
              ContinuousClock.now < projectionDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        expectNoDifference(model.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, enabled)
        expectNoDifference(model.agentSidebarVisibility, visibility)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        if originMutation {
            let index = try #require(model.conversations.firstIndex { $0.id == chatID })
            let binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = .init(accountID: "other", agentID: owner.id)
            model.conversations[index].agentBinding = binding
        }
        barrier.open()
        for _ in 0..<1_000 {
            if !model.running.contains(chatID) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.running.contains(chatID))
        expectNoDifference(barrier.timedOut, false)
        expectNoDifference(barrier.injectedCount, 1)
        if quotaFailure { #expect(model.errorMessage != nil) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: chatID))
        let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
        })
        expectNoDifference(card.lifecycle, .approved)
        expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == "COMMIT_OWN_NOTIFICATION_SNAPSHOT" }.count, 1)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap()
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.notifyOnAgentUpdates, enabled)
        expectNoDifference(reopened.agents.first { $0.id == owner.id }?.instructions, owner.instructions)
        expectNoDifference(reopened.agents.first { $0.id == peer.id }?.notifyOnAgentUpdates, true)
        expectNoDifference(reopened.agentSidebarVisibility, visibility)
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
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

    @Test(arguments: ["approve", "deny", "stop", "account"], ["create", "update", "create-github", "update-github", "create-pr-ci", "update-pr-ci", "create-slack", "update-slack", "create-group", "update-group", "create-mixed", "update-mixed", "create-linear", "update-linear", "create-cycle", "update-cycle", "create-sentry", "update-sentry", "create-pagerduty", "update-pagerduty", "create-teams", "update-teams"])
    func routineWritesShowCompleteReviewAndRespectLifecycle(mode: String, scenario: String) async throws {
        let action = scenario.hasPrefix("create") ? "create" : "update"
        let prCI = scenario.hasSuffix("pr-ci")
        let github = scenario.hasSuffix("github") || prCI, slack = scenario.hasSuffix("slack"), linear = scenario.hasSuffix("linear"), cycle = scenario.hasSuffix("cycle"), sentry = scenario.hasSuffix("sentry"), pagerDuty = scenario.hasSuffix("pagerduty"), teams = scenario.hasSuffix("teams")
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
            if prCI { fields["trigger"] = ["type": "github", "repo": "example/project", "events": ["pr-ci-passed"], "ciBranch": "main", "ciPullRequestNumber": 123] }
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
        expectNoDifference(metadata["agentRoutineGitHubPRCITrigger"], prCI ? "true" : nil)
        expectNoDifference(metadata["agentRoutineSlackTrigger"], slack || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineLinearTrigger"], linear || cycle || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineSentryTrigger"], sentry || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutinePagerDutyTrigger"], pagerDuty || group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineTeamsTrigger"], teams ? "true" : nil)
        expectNoDifference(metadata["agentRoutineAnyOfTrigger"], group ? "true" : nil)
        expectNoDifference(metadata["agentRoutineTimeGroupTrigger"], mixed ? "true" : nil)
        let trigger: AutomationTrigger = prCI ? .platform(.github(try .init(repo: "example/project", events: ["pr-ci-passed"], ciBranch: "main", ciPullRequestNumber: 123))) : teams ? try teamsRoutineTrigger() : cycle ? try cycleRoutineTrigger() : pagerDuty ? try pagerDutyRoutineTrigger() : sentry ? try sentryRoutineTrigger() : linear ? try linearRoutineTrigger() : group ? try (mixed ? mixedGroupTrigger() : eventGroupTrigger()) : github ? .platform(.github(try .init(repo: "example/project", events: ["review-approved", "ci-failed"],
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
          ["pause", "resume", "delete", "create", "update", "create-github", "update-github", "create-pr-ci", "update-pr-ci", "create-slack", "update-slack", "create-group", "update-group", "create-mixed", "update-mixed", "create-linear", "update-linear", "create-cycle", "update-cycle", "create-sentry", "update-sentry", "create-pagerduty", "update-pagerduty", "create-teams", "update-teams"])
    func routinePreviewRendersInSevenLanguages(language: String, scenario: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        let prCI = scenario.hasSuffix("pr-ci")
        let github = scenario.hasSuffix("github") || prCI, slack = scenario.hasSuffix("slack"), linear = scenario.hasSuffix("linear"), cycle = scenario.hasSuffix("cycle"), sentry = scenario.hasSuffix("sentry"), pagerDuty = scenario.hasSuffix("pagerduty"), teams = scenario.hasSuffix("teams")
        let mixed = scenario.hasSuffix("mixed")
        let group = scenario.hasSuffix("group") || mixed
        let action = scenario.replacingOccurrences(of: "-pr-ci", with: "").replacingOccurrences(of: "-github", with: "").replacingOccurrences(of: "-slack", with: "").replacingOccurrences(of: "-group", with: "").replacingOccurrences(of: "-mixed", with: "").replacingOccurrences(of: "-linear", with: "").replacingOccurrences(of: "-cycle", with: "").replacingOccurrences(of: "-sentry", with: "").replacingOccurrences(of: "-pagerduty", with: "").replacingOccurrences(of: "-teams", with: "")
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
                if prCI { metadata["agentRoutineGitHubPRCITrigger"] = "true" }
                let trigger = AutomationTrigger.platform(.github(try (prCI
                    ? .init(repo: "example/project", events: ["pr-ci-passed"], ciBranch: "main", ciPullRequestNumber: 123)
                    : .init(repo: "example/project", events: ["review-approved", "ci-failed"], ciBranch: "main", userAllowlist: ["author", "reviewer"]))))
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
        let disclosure = "Approval saves a Teams definition only. Teams events cannot run because trusted user identity is unavailable; the signed-in-user restriction stays on and regex stays off. Use exact IDs and literal text; empty channel IDs allow any channel in the selected teams. Other OR conditions and explicit Run Now may still run and incur model costs. No connection, login or tool permissions are granted."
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
        let workspace = FileManager.default.temporaryDirectory.appending(path: "avatar-app-source-\(UUID())")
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
        let workspace = FileManager.default.temporaryDirectory.appending(path: "avatar-route-\(UUID())")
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

    @Test(arguments: ["draft", "silent"])
    func directInspectionCanPublishWithoutRepeatingTheRead(mode: String) async throws {
        let (root, model, _, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("reminder for the same direct conversation") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.calls.contains { $0.name == "SearchMemory" } && $0.results.allSatisfy { !$0.isError } })
                if mode == "draft" { #expect(request.toolExchanges.contains { $0.assistantText == "PRIVATE INSPECTION DRAFT" }) }
                do {
                    _ = try await execute(.init(id: "repeat", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
                    Issue.record("Reminder must not execute another inspection")
                } catch { #expect(error as? ToolLoopError == .unknownTool("SearchMemory")) }
                let result = try await execute(.init(id: "publish", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Public inspection result"])))
                #expect(!result.isError)
                return "PASS"
            }
            let result = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            #expect(!result.isError)
            return mode == "draft" ? "PRIVATE INSPECTION DRAFT" : ""
        })
        let chat = try #require(await model.addConversation(agentID: owner.id))
        model.selection = chat; await model.refreshModels()
        model.draft = "Look up relevant saved information"
        model.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.isConversationWorking(chat) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isConversationWorking(chat))
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        let messages = try #require(model.conversations.first { $0.id == chat }).messages
        #expect(messages.contains { $0.text == "Public inspection result" })
        #expect(!messages.contains { $0.text.contains("PRIVATE INSPECTION DRAFT") || $0.text.contains("reminder for the same direct conversation") })
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test(arguments: ["result", "pass", "draft", "two-messages", "read-first"])
    func directProgressThenSilentInspectionCanPublishAClosingResult(mode: String) async throws {
        let (root, model, _, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("reminder for the same direct conversation") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                let calls = request.toolExchanges.flatMap(\.calls).map(\.name)
                expectNoDifference(calls, ["SendMessage", "SearchMemory"])
                do {
                    _ = try await execute(.init(id: "repeat", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
                    Issue.record("Closing reminder must not repeat the inspection")
                } catch { #expect(error as? ToolLoopError == .unknownTool("SearchMemory")) }
                let result = try await execute(.init(id: "final", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Inspection result"])))
                #expect(!result.isError)
                return "PASS"
            }
            if mode == "read-first" {
                _ = try await execute(.init(id: "early-read", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            }
            let progress = try await execute(.init(id: "progress", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Checking now"])))
            #expect(!progress.isError)
            if mode == "two-messages" {
                let second = try await execute(.init(id: "second", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Already finished"])))
                #expect(!second.isError)
            }
            if mode != "read-first" {
                let read = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
                #expect(!read.isError)
            }
            if mode == "pass" { return "PASS" }
            if mode == "draft" { return "PRIVATE DRAFT AFTER READING" }
            return ""
        })
        let chat = try #require(await model.addConversation(agentID: owner.id))
        model.selection = chat; await model.refreshModels()
        model.draft = "Look up relevant saved information"; model.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.isConversationWorking(chat) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isConversationWorking(chat))
        let requests = await probe.requests
        expectNoDifference(requests.count, mode == "result" ? 2 : 1)
        let messages = try #require(model.conversations.first { $0.id == chat }).messages
        #expect(messages.filter { $0.text == "Checking now" }.count == 1)
        #expect(messages.filter { $0.text == "Inspection result" }.count == (mode == "result" ? 1 : 0))
        #expect(!messages.contains { $0.text.contains("PRIVATE DRAFT AFTER READING") || $0.text.contains("reminder for the same direct conversation") })
    }

    @Test(arguments: ["stop", "model"])
    func closingReminderCannotPublishAfterOriginalTurnIsRevoked(mode: String) async throws {
        let (root, model, _, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap()
        let gate = ClosingReminderGate()
        await model.registry.register(ManagingAgentProvider { request, execute in
            if request.messages.contains(where: { $0.text.contains("reminder for the same direct conversation") }) {
                await gate.hold()
                _ = try? await execute(.init(id: "late-result", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "MUST NOT PUBLISH"])))
                return ""
            }
            _ = try await execute(.init(id: "progress", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Checking now"])))
            _ = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            return ""
        })
        let chat = try #require(await model.addConversation(agentID: owner.id))
        model.selection = chat; await model.refreshModels()
        model.draft = "Look up relevant saved information"; model.send()
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(await gate.waiting) && ContinuousClock.now < startDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.waiting)
        if mode == "stop" { model.cancel() }
        else {
            let index = try #require(model.conversations.firstIndex { $0.id == chat })
            model.conversations[index].modelID = "changed"
        }
        await gate.release()
        let finishDeadline = ContinuousClock.now.advanced(by: .seconds(10))
        while model.isConversationWorking(chat) && ContinuousClock.now < finishDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.isConversationWorking(chat))
        let stored = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: chat))
        #expect(stored.messages.filter { $0.text == "Checking now" }.count == 1)
        #expect(!stored.messages.contains { $0.text == "MUST NOT PUBLISH" })
    }

    @Test(arguments: [false, true])
    func groupInspectionDraftCanPublishWithoutRepeatingOtherTools(tryDelegation: Bool) async throws {
        let (root, model, groupID, sender, peer) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.calls.contains { $0.name == "SearchMemory" } })
                if tryDelegation {
                    do {
                        _ = try await execute(.init(id: "repeat-delegation", name: "SendToAgent",
                            argumentsJSON: JSONEncoder().encode(["recipientID": peer.id.uuidString, "message": "MUST_NOT_SEND"])))
                        Issue.record("Reminder must not execute delegation")
                    } catch { #expect(error as? ToolLoopError == .unknownTool("SendToAgent")) }
                }
                let result = try await execute(.init(id: "publish", name: "SendMessage",
                    argumentsJSON: JSONEncoder().encode(["text": "Public inspection result"])))
                #expect(!result.isError)
                return "PASS"
            }
            let result = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            #expect(!result.isError)
            return "PRIVATE INSPECTION DRAFT"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Look up relevant saved information")
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        let messages = model.groupMessages[groupID] ?? []
        #expect(messages.contains { $0.senderID == sender.id && $0.text == "Public inspection result" })
        #expect(!messages.contains { $0.text.contains("PRIVATE INSPECTION DRAFT") })
        expectNoDifference(model.agentMessages, [])
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
    }

    @Test(arguments: [false, true])
    func groupInspectionReminderRejectsOversizedPrivateContext(oversized: Bool) async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                let result = try await execute(.init(id: "publish", name: "SendMessage",
                    argumentsJSON: JSONEncoder().encode(["text": "Public result"])))
                #expect(!result.isError)
                return "PASS"
            }
            let result = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            #expect(!result.isError)
            return oversized ? String(repeating: "X", count: 32_001) : "Private draft"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Look up relevant saved information")
        let requests = await probe.requests
        expectNoDifference(requests.count, oversized ? 1 : 2)
        let messages = model.groupMessages[groupID] ?? []
        #expect(messages.contains { $0.senderID == sender.id && $0.text == "Public result" } == !oversized)
        #expect(!messages.contains { $0.text.contains("Private draft") || $0.text.contains("host-bound reminder") })
    }

    @Test func failedGroupInspectionDoesNotTriggerAReminder() async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                Issue.record("A failed inspection must not trigger another model pass")
                return "PASS"
            }
            do {
                _ = try await execute(.init(id: "invalid-inspection", name: "SearchMemory", argumentsJSON: Data(#"{"query":" "}"#.utf8)))
                Issue.record("Invalid search unexpectedly succeeded")
            } catch { }
            return "Private draft after failed inspection"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Look up relevant saved information")
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        let messages = model.groupMessages[groupID] ?? []
        #expect(!messages.contains { $0.text.contains("Private draft") || $0.text.contains("host-bound reminder") })
        let activities = messages.filter { $0.senderID == sender.id }.flatMap(\.toolActivities)
        #expect(activities.contains { $0.name == "SearchMemory" && $0.status == .failed }, "Activities: \(activities)")
    }

    @Test(arguments: ["result", "pass", "draft", "two-messages", "read-first"])
    func groupProgressThenSilentInspectionCanPublishAClosingResult(mode: String) async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                expectNoDifference(request.toolExchanges.flatMap(\.calls).map(\.name), ["SendMessage", "SearchMemory"])
                do {
                    _ = try await execute(.init(id: "repeat", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
                    Issue.record("Closing reminder must not repeat the inspection")
                } catch { #expect(error as? ToolLoopError == .unknownTool("SearchMemory")) }
                let result = try await execute(.init(id: "final", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Inspection result"])))
                #expect(!result.isError)
                return "PASS"
            }
            if mode == "read-first" {
                _ = try await execute(.init(id: "early-read", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            }
            let progress = try await execute(.init(id: "progress", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Checking now"])))
            #expect(!progress.isError)
            if mode == "two-messages" {
                let second = try await execute(.init(id: "second", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Already finished"])))
                #expect(!second.isError)
            }
            if mode != "read-first" {
                let read = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
                #expect(!read.isError)
            }
            if mode == "pass" { return "PASS" }
            if mode == "draft" { return "PRIVATE GROUP DRAFT AFTER READING" }
            return ""
        })
        await model.sendGroupMessage(groupID: groupID, text: "Look up relevant saved information")
        let requests = await probe.requests
        expectNoDifference(requests.count, mode == "result" ? 2 : 1)
        let messages = model.groupMessages[groupID] ?? []
        #expect(messages.filter { $0.senderID == sender.id && $0.text == "Checking now" }.count == 1)
        #expect(messages.filter { $0.senderID == sender.id && $0.text == "Inspection result" }.count == (mode == "result" ? 1 : 0))
        #expect(!messages.contains { $0.text.contains("PRIVATE GROUP DRAFT AFTER READING") || $0.text.contains("host-bound reminder") })
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
    }

    @Test func groupClosingReminderCannotPublishAfterStop() async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = ClosingReminderGate()
        await model.registry.register(ManagingAgentProvider { request, execute in
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                await gate.hold()
                _ = try? await execute(.init(id: "late", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "MUST NOT PUBLISH"])))
                return ""
            }
            _ = try await execute(.init(id: "progress", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": "Checking now"])))
            _ = try await execute(.init(id: "inspect", name: "SearchMemory", argumentsJSON: Data("{}".utf8)))
            return ""
        })
        let task = Task { await model.sendGroupMessage(groupID: groupID, text: "Look up relevant saved information") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(await gate.waiting) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.waiting)
        let stopping = Task { await model.stopGroup(id: groupID) }
        try await Task.sleep(for: .milliseconds(100))
        await gate.release(); await stopping.value; await task.value
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let reopened = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let messages = await reopened.messages(groupID: groupID)
        #expect(messages.filter { $0.senderID == sender.id && $0.text == "Checking now" }.count == 1)
        #expect(!messages.contains { $0.text == "MUST NOT PUBLISH" })
    }

    @Test func groupWorkflowInspectionDraftCanPublishWithoutChangingTheWorkflow() async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let workflow = AgentWorkflow(id: "owned", agentID: sender.id, name: "Existing workflow",
                                     isEnabled: false, steps: [.prompt("PRIVATE WORKFLOW BODY")])
        #expect(await model.saveWorkflow(workflow))
        let before = try Data(contentsOf: root.appending(path: "workflows.json"))
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.calls.contains { $0.name == "ReadOwnWorkflow" } })
                let result = try await execute(.init(id: "publish", name: "SendMessage",
                    argumentsJSON: JSONEncoder().encode(["text": "Workflow reviewed"])))
                #expect(!result.isError)
                return "PASS"
            }
            let result = try await execute(.init(id: "inspect", name: "ReadOwnWorkflow",
                argumentsJSON: JSONEncoder().encode(["id": "owned"])))
            #expect(!result.isError && result.wireText.contains("PRIVATE WORKFLOW BODY"))
            return "PRIVATE WORKFLOW DRAFT"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Review your saved workflow")
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        let messages = model.groupMessages[groupID] ?? []
        #expect(messages.contains { $0.senderID == sender.id && $0.text == "Workflow reviewed" })
        #expect(!String(decoding: try JSONEncoder().encode(messages), as: UTF8.self).contains("PRIVATE WORKFLOW"))
        expectNoDifference(try Data(contentsOf: root.appending(path: "workflows.json")), before)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
    }

    @Test func groupChannelStatusDraftCanPublishWithoutRepeatingTheCheck() async throws {
        let (root, model, groupID, sender, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ManagementWakeProbe()
        await model.registry.register(ManagingAgentProvider { request, execute in
            await probe.record(request)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.calls.contains { $0.name == "GetChannelStatus" } })
                let result = try await execute(.init(id: "publish", name: "SendMessage",
                    argumentsJSON: JSONEncoder().encode(["text": "Slack is not configured"])))
                #expect(!result.isError)
                return "PASS"
            }
            let result = try await execute(.init(id: "status", name: "GetChannelStatus",
                argumentsJSON: JSONEncoder().encode(["platform": "slack"])))
            #expect(!result.isError && result.wireText.contains("not_configured"))
            return "PRIVATE STATUS DRAFT"
        })
        await model.sendGroupMessage(groupID: groupID, text: "Check your Slack connection")
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        let messages = model.groupMessages[groupID] ?? []
        #expect(messages.contains { $0.senderID == sender.id && $0.text == "Slack is not configured" })
        #expect(!messages.contains { $0.text.contains("PRIVATE STATUS DRAFT") })
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty)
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

    @Test(arguments: ["profile", "visibility"])
    func approvedChangesFromAnotherHostRevokeLinksEvenAfterValuesAreRestored(mode: String) async throws {
        let (root, first, groupID, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await first.bootstrap()
        let chatID = try #require(await first.addConversation(agentID: owner.id))
        let other = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sequence = ManagementChangeSequence()
        await other.registry.register(ManagingAgentProvider { _, execute in
            let index = await sequence.next()
            let arguments: Data
            if mode == "profile" {
                let name = index == 0 ? "Temporary engineer" : "Engineer"
                arguments = try JSONSerialization.data(withJSONObject: ["target": "profile", "action": "set", "name": name])
            } else {
                arguments = try JSONSerialization.data(withJSONObject: ["target": "settings", "action": "set", "hidden_from_sidebar": index == 0])
            }
            let result = try await execute(.init(id: ToolCallID(rawValue: "change-\(index)"), name: "update_state", argumentsJSON: arguments))
            #expect(!result.isError)
            return "PASS"
        })
        await other.bootstrap(); await other.setAutomationRuntimeActive(false)
        await other.setAutoReviewEnabled(true); await other.setAutoReviewRules(allow: ["update_state"], ask: [])
        #expect(other.groupContextLink(conversationID: chatID) == nil)
        let review = try #require(await first.reviewGroupContextLink(conversationID: chatID, groupID: groupID))
        #expect(first.saveGroupContextLink(review))
        for index in 0..<2 {
            let run = Task { await other.sendGroupMessage(groupID: groupID, text: "Apply approved change \(index)") }
            let approval = try await pending(other, tool: "update_state")
            await other.resolveGroupApproval(approval, groupID: groupID, approve: true)
            await run.value
        }
        #expect(other.agents.first { $0.id == owner.id }?.name == "Engineer")
        #expect(!other.hiddenConversations.contains { $0.id == chatID })
        #expect(try GroupContextLinkStore(url: root.appending(path: "group-context-links.json")).links().isEmpty)
    }

    @Test(arguments: ["approved", "revoked"])
    func linkedDirectTurnCanCommitItsApprovedProfileChangeBeforeStopping(mode: String) async throws {
        let (root, model, groupID, owner, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        await model.registry.register(ManagingAgentProvider { request, execute in
            #expect(request.messages.contains { $0.text.contains("User-approved linked group context follows") })
            _ = try await execute(.init(id: "approved-linked-profile", name: "update_state",
                argumentsJSON: Data(#"{"target":"profile","action":"set","name":"Updated engineer"}"#.utf8)))
            return "LATE_RESPONSE"
        })
        let chatID = try #require(await model.addConversation(agentID: owner.id))
        model.selection = chatID; try await model.loadAllMessages(for: chatID); await model.refreshModels()
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while (model.isLoadingModels || model.selectedConversationConfigurationError != nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.selectedConversationConfigurationError == nil && !model.isLoadingModels)
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let writer = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        _ = try await writer.postUserMessage("SHARED_CONTEXT", groupID: groupID)
        let review = try #require(await model.reviewGroupContextLink(conversationID: chatID, groupID: groupID))
        try #require(model.saveGroupContextLink(review))
        model.draft = "Change the public profile"; model.send()
        let approval = try await pending(model, tool: "update_state")
        if mode == "revoked" {
            try GroupContextLinkStore(url: root.appending(path: "group-context-links.json")).remove(review.link)
        }
        model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id))
        let completion = ContinuousClock.now.advanced(by: .seconds(8))
        while model.isConversationWorking(chatID), ContinuousClock.now < completion { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.isConversationWorking(chatID))
        #expect(model.agents.first { $0.id == owner.id }?.name == (mode == "approved" ? "Updated engineer" : "Engineer"))
        #expect(try GroupContextLinkStore(url: root.appending(path: "group-context-links.json")).links().isEmpty)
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
