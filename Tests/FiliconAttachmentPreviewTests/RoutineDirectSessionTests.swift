import Foundation
import Combine
import Testing
import CustomDump
import CSQLite
import FiliconAgents
import FiliconAppServices
import FiliconAutomations
import FiliconDomain
import FiliconProviderKit
import FiliconLocalTools
import FiliconAutoReview
@testable import Filicon

private actor RoutineDirectProbe {
    var plain: [InferenceRequest] = []
    var shared: [InferenceRequest] = []
    var acknowledgments: [InferenceRequest] = []
    var acknowledgmentResults: [Bool] = []
    var acknowledgmentWriteResults: [NormalizedToolResult] = []
    var acknowledgmentWriteErrors: [String] = []
    var activityCardsAtInference: [Bool] = []
    var reactionResults: [NormalizedToolResult] = []
    var reactionAttempts = 0
    func recordReactionAttempt() { reactionAttempts += 1 }
    func recordReaction(_ result: NormalizedToolResult) { reactionResults.append(result) }
    func recordPlain(_ request: InferenceRequest) { plain.append(request) }
    func recordAcknowledgment(_ request: InferenceRequest) { acknowledgments.append(request) }
    func recordAcknowledgmentResult(_ succeeded: Bool) { acknowledgmentResults.append(succeeded) }
    func recordAcknowledgmentWriteResult(_ value: NormalizedToolResult) { acknowledgmentWriteResults.append(value) }
    func recordAcknowledgmentWriteError(_ error: String) { acknowledgmentWriteErrors.append(error) }
    func recordShared(_ request: InferenceRequest, activityCardExists: Bool? = nil) -> Int {
        shared.append(request)
        if let activityCardExists { activityCardsAtInference.append(activityCardExists) }
        return shared.filter { $0.conversationID == request.conversationID }.count
    }
}
private actor RoutineDirectGate {
    var started = false
    var open = false
    var continuation: CheckedContinuation<Void, any Error>?
    func wait() async throws {
        started = true
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { value in
                if open { value.resume() } else { continuation = value }
            }
        } onCancel: { Task { await self.release(cancelled: true) } }
    }
    func release(cancelled: Bool = false) {
        open = true
        if cancelled { continuation?.resume(throwing: CancellationError()) } else { continuation?.resume() }
        continuation = nil
    }
}
private struct RoutineDirectProvider: InteractiveToolProvider {
    var supportsTools = true
    var descriptor: ProviderDescriptor {
        .init(id: "routine-direct-fixture", displayName: "Routine direct fixture", requiresAPIKey: false, supportsToolCalling: supportsTools)
    }
    let probe: RoutineDirectProbe
    var gate: RoutineDirectGate? = nil
    var question = false
    var silent = false
    var reacts = false
    var ignoresReactionCancellation = false
    var writeRoot: URL? = nil
    var peerID: UUID? = nil
    var activityStoreURL: URL? = nil
    var acknowledgmentGate: RoutineDirectGate? = nil
    var acknowledgmentFails = false
    var ignoresAcknowledgmentCancellation = false
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.recordPlain(request)
                continuation.yield(.textDelta("LEGACY_DIRECT")); continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if request.messages.contains(where: { $0.role == .system && $0.text.contains("host-bound automation activity answer") }) {
                        await probe.recordAcknowledgment(request)
                        do { try await acknowledgmentGate?.wait() }
                        catch { if !ignoresAcknowledgmentCancellation { throw error } }
                        if acknowledgmentFails { throw ProviderError.transport("Isolated acknowledgment failure") }
                        if let writeRoot {
                            do {
                                let result = try await executeTool(.init(id: "activity-write", name: "local__write_file",
                                    argumentsJSON: JSONEncoder().encode(["root": writeRoot.path, "path": "activity-created.txt", "content": "APPROVED_ACTIVITY_WRITE"])))
                                await probe.recordAcknowledgmentWriteResult(result)
                            } catch {
                                await probe.recordAcknowledgmentWriteError(error.localizedDescription)
                                throw error
                            }
                        }
                        do {
                            let result = try await executeTool(.init(id: "activity-ack", name: "SendMessage",
                                argumentsJSON: JSONEncoder().encode(["text": "ACK_SELECTED_CHOICE"])))
                            await probe.recordAcknowledgmentResult(!result.isError)
                        } catch { await probe.recordAcknowledgmentResult(false); throw error }
                        continuation.yield(.textDelta("PRIVATE_ACTIVITY_ACK"))
                        continuation.yield(.completed(.stop)); continuation.finish()
                        return
                    }
                    let activityCardExists: Bool?
                    if let activityStoreURL {
                        let chat = try await ConversationStore(fileURL: activityStoreURL).conversation(id: request.conversationID)
                        activityCardExists = chat?.messages.flatMap(\.transcriptCards).contains { card in
                            if case .widget(let widget) = card.payload { return widget.automationActivity != nil }
                            return false
                        } == true
                    } else { activityCardExists = nil }
                    let index = await probe.recordShared(request, activityCardExists: activityCardExists)
                    do { try await gate?.wait() }
                    catch { if !reacts || !ignoresReactionCancellation { throw error } }
                    if reacts {
                        #expect(request.tools.contains { $0.name == "ReactToMessage" })
                        let target = try #require(request.messages.first { $0.role == .user && $0.text == "REVIEWED_HISTORY" })
                        let address = try #require(target.shortAddress)
                        await probe.recordReactionAttempt()
                        let result = try await executeTool(.init(id: "routine-reaction", name: "ReactToMessage",
                            argumentsJSON: JSONEncoder().encode(["message_address": address, "emoji": "👍"])))
                        await probe.recordReaction(result)
                        continuation.yield(.completed(.stop)); continuation.finish()
                        return
                    }
                    let owner = request.messages.first?.text.contains("DIRECT_PERSONA") == true
                    if owner, index == 1, let peerID {
                        _ = try await executeTool(.init(id: "routine-peer", name: "SendToAgent",
                            argumentsJSON: JSONEncoder().encode(["recipientID": peerID.uuidString, "message": "Review only the explicitly delivered fixture task."])))
                    }
                    if let writeRoot {
                        _ = try await executeTool(.init(id: "routine-write", name: "local__write_file",
                            argumentsJSON: JSONEncoder().encode(["root": writeRoot.path, "path": "routine-created.txt", "content": "APPROVED_DIRECT_WRITE"])))
                    }
                    if question, request.messages.contains(where: { $0.role == .system && $0.text.contains("host-bound background routine wake") }) {
                        _ = try await executeTool(.init(id: "routine-choice", name: "SendMessage",
                            argumentsJSON: Data(#"{"type":"widget","widget":{"prompt":"Which fixture?","options":[{"label":"Inspect only","value":"Inspect only"}]}}"#.utf8)))
                        Issue.record("A routine question must end the current turn")
                    } else if !silent {
                        _ = try await executeTool(.init(id: "routine-result", name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["text": peerID != nil && !owner ? "PEER_DIRECT_RESULT" : "SHARED_DIRECT_RESULT"])))
                    }
                    continuation.yield(.usage(.init(inputTokens: 8, outputTokens: 3)))
                    continuation.yield(.textDelta("PRIVATE_ASSISTANT_TEXT"))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor RoutineSettingsProbe {
    var requests: [InferenceRequest] = []
    var results: [Bool] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
    func recordResult(_ succeeded: Bool) { results.append(succeeded) }
}

private struct RoutineSettingsProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "routine-direct-fixture", displayName: "Routine settings fixture", requiresAPIKey: false)
    let enabled: Bool
    let probe: RoutineSettingsProbe
    let gate: RoutineDirectGate?
    var delegatedRecipientID: UUID? = nil
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let isPeer = request.messages.first?.text.contains("PEER_PERSONA") == true
                if let delegatedRecipientID, !isPeer {
                    do {
                        if request.messages.last?.text.hasPrefix("Incoming peer message") != true {
                            let result = try await executeTool(.init(id: "routine-settings-delegation", name: "SendToAgent",
                                argumentsJSON: JSONEncoder().encode(["recipientID": delegatedRecipientID.uuidString,
                                    "message": "Change your own notifications: DELEGATED_ROUTINE_SETTINGS_TASK"])))
                            #expect(!result.isError)
                        }
                        continuation.yield(.completed(.stop)); continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                    return
                }
                await probe.record(request)
                // Deliberately call the real executor even if the provider's
                // wait was cancelled. Host admission must reject late tools.
                do { try await gate?.wait() } catch {}
                do {
                    #expect(request.tools.contains { $0.name == "update_state" })
                    if delegatedRecipientID == nil {
                        #expect(request.messages.contains { $0.role == .system && $0.text.contains("host-bound background routine wake") })
                    } else {
                        #expect(request.messages.contains { $0.text.contains("DELEGATED_ROUTINE_SETTINGS_TASK") })
                    }
                    let result = try await executeTool(.init(id: "routine-notification", name: "update_state",
                        argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                    await probe.recordResult(!result.isError)
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { await probe.recordResult(false); continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct ActivitySettingsProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "routine-direct-fixture", displayName: "Activity settings fixture", requiresAPIKey: false)
    let enabled: Bool
    let answer: SpendGuardAnswer
    let probe: RoutineSettingsProbe
    let gate: RoutineDirectGate?
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                let acknowledgment = request.messages.contains {
                    $0.role == .system && $0.text.contains("host-bound automation activity answer")
                }
                // Continue into the real tool after cancellation so this tests
                // the host's original grant, not provider cooperation.
                do { try await gate?.wait() } catch {}
                do {
                    expectNoDifference(request.messages.last?.text,
                        acknowledgment ? answer.modelAcknowledgmentReminder : "FRESH_ACTIVITY_SETTINGS_REQUEST")
                    #expect(request.tools.contains { $0.name == "update_state" })
                    let result = try await executeTool(.init(id: "activity-notification", name: "update_state",
                        argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                    await probe.recordResult(!result.isError)
                    if acknowledgment { continuation.yield(.textDelta("PRIVATE_ACTIVITY_SETTINGS_DRAFT")) }
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { await probe.recordResult(false); continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Routine direct sessions", .timeLimit(.minutes(1)))
@MainActor struct RoutineDirectSessionTests {
    private let base = Date(timeIntervalSince1970: 1_000)
    // Fixed future answer prevents a wall-clock scheduler run when the isolated
    // resumed fixture is bootstrapped again to check non-replay.
    private let acknowledgmentAt = Date(timeIntervalSince1970: 1_900_000_000)
    private func fixture(gate: RoutineDirectGate? = nil, question: Bool = false, silent: Bool = false, write: Bool = false, peer: Bool = false, activityProbe: Bool = false, reacts: Bool = false, ignoresReactionCancellation: Bool = false,
                         addressedHistory: Bool = false, linkedGroupContext: Bool = false,
                         root: URL? = nil, quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> (URL, AppModel, Automation, UUID, RoutineDirectProbe) {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "filicon-routine-direct-\(UUID())")
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await service.create(name: "Reviewed agent", instructions: "DIRECT_PERSONA",
            providerID: "routine-direct-fixture", modelID: "fixture", at: base)
        try await service.applyMemoryChange(.init(operation: .write, memory: .init(accountID: "local", agentID: agent.id,
            fact: "PRIVATE_SAVED_FACT", createdAt: base)), lifetime: .init())
        if peer {
            let profile = try await service.create(name: "Peer", instructions: "PEER_PERSONA",
                providerID: agent.providerID, modelID: agent.modelID, at: base.addingTimeInterval(1))
            try await service.applyMemoryChange(.init(operation: .write, memory: .init(accountID: "local", agentID: profile.id,
                fact: "PRIVATE_PEER_FACT", createdAt: base)), lifetime: .init())
        }
        let routines = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let initial = try await routines.save(.init(agentID: agent.id, name: "Reviewed routine", prompt: "DIRECT_ROUTINE_TASK",
            trigger: .cron(expression: "@hourly", timeZoneIdentifier: "UTC"), enabled: false, createdAt: base), now: base)
        var conversation = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000000051")!, title: "Reviewed conversation",
            providerID: agent.providerID, modelID: agent.modelID, messages: [.init(role: .user, text: "REVIEWED_HISTORY", createdAt: base)], updatedAt: base)
        conversation.agentBinding = .init(accountID: "local", agentID: agent.id)
        // Reaction targets are canonical addressed history before admission;
        // don't compare address allocation against an unaddressed import.
        if reacts || addressedHistory { DirectMessageAddressing.assignMissing(in: &conversation) }
        let unrelated = Conversation(title: "Other chat", messages: [.init(role: .user, text: "UNRELATED_PRIVATE_HISTORY", createdAt: base)])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([conversation, unrelated])
        if linkedGroupContext {
            let groups = try GroupService(agents: service, storeURL: root.appending(path: "groups.json"))
            let group = try await groups.create(name: "Linked group", memberIDs: [agent.id])
            _ = try await groups.postUserMessage("LINKED_GROUP_MUST_NOT_REACH_BACKGROUND", groupID: group.id)
            let links = try GroupContextLinkStore(url: root.appending(path: "group-context-links.json"))
            try links.save(.init(accountID: "local", conversationID: conversation.id, agentID: agent.id, groupID: group.id,
                memberIDs: group.memberIDs, identityDigest: GroupContextLink.digest(profile: agent, reasoning: conversation.reasoningEffort)),
                commit: { try $0() })
        }
        let model: AppModel
        if write {
            let generation = UUID(), key = LocalToolRuntime.randomSessionKey()
            let authenticator = LocalSessionAuthenticator(sessionKey: key)
            let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
                authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
            let runtime = LocalToolRuntime(workspaceStore: WorkspaceAuthorizationStore(fileURL: root.appending(path: "bookmarks.json")),
                generation: generation, sessionKey: key, helper: host)
            model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime,
                quotaFaultInjector: quotaFaultInjector)
            _ = try await runtime.workspaceStore.authorize(root)
            try await model.localToolPermissionPolicy.setChoice(.ask, for: .writeFile)
        } else { model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: quotaFaultInjector) }
        let probe = RoutineDirectProbe()
        await model.registry.register(RoutineDirectProvider(probe: probe, gate: gate, question: question, silent: silent, reacts: reacts, ignoresReactionCancellation: ignoresReactionCancellation, writeRoot: write ? root : nil,
            activityStoreURL: activityProbe ? root.appending(path: "conversations.json") : nil))
        await model.bootstrap()
        // Bootstrap must not fire a wall-clock overdue fixture or race account
        // restoration. Pause only this isolated scheduler, then arm the routine.
        await model.setAutomationRuntimeActive(false)
        await model.setAutomationEnabled(id: initial.id, enabled: true)
        let automation = try #require(model.automations.first { $0.id == initial.id })
        try await model.loadAllMessages(for: conversation.id)
        model.selectRoute(.conversation(conversation.id))
        return (root, model, automation, conversation.id, probe)
    }
    private func approve(_ model: AppModel, automation: Automation, id: UUID, memory: Bool = false) async throws {
        let edit = try #require(model.beginRoutineDirectSessionEdit(automation))
        try #require(await model.saveRoutineDirectSession(edit, conversationID: id, memoryAccess: memory ? .savedFacts : .none))
    }

    @Test(arguments: [false, true])
    func foregroundGroupContextConsentDoesNotGrantTheBoundBackgroundRoutineAccess(memory: Bool) async throws {
        let (root, model, routine, id, probe) = try await fixture(linkedGroupContext: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(model.groupContextLink(conversationID: id) != nil)
        let bytes = try Data(contentsOf: root.appending(path: "group-context-links.json"))
        try await approve(model, automation: routine, id: id, memory: memory)
        await model.runAutomationNow(id: routine.id)
        let requests = await probe.shared
        try #require(requests.count == 1)
        let wire = requests[0].messages.map(\.text).joined(separator: "\n")
        #expect(!wire.contains("LINKED_GROUP_MUST_NOT_REACH_BACKGROUND") && !wire.contains("User-approved linked group context follows"))
        expectNoDifference(try Data(contentsOf: root.appending(path: "group-context-links.json")), bytes)
    }
    private func eventually(_ condition: () async -> Bool) async throws {
        for _ in 0..<800 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Direct routine did not reach the expected boundary")
        throw AutomationDirectSessionError.unavailable
    }
    private func currentRun(in root: URL, automationID: UUID) throws -> AutomationRun {
        // A second live AutomationService would perform restart recovery and
        // rewrite the active run. Read only this isolated fixture's snapshot.
        struct History: Decodable { let runs: [AutomationRun] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(History.self, from: Data(contentsOf: root.appending(path: "automations.json")))
        return try #require(snapshot.runs.last { $0.automationID == automationID })
    }
    private func pausedActivityFixture(gate: RoutineDirectGate? = nil, fails: Bool = false, ignoresCancellation: Bool = false, write: Bool = false,
        root: URL? = nil, addressedHistory: Bool = false,
        quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> (URL, AppModel, Automation, UUID, RoutineDirectProbe) {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "filicon-activity-ack-\(UUID())")
        let profiles = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try await profiles.create(name: "Activity owner", instructions: "DIRECT_PERSONA",
            providerID: "routine-direct-fixture", modelID: "fixture", at: base)
        try await profiles.applyMemoryChange(.init(operation: .write, memory: .init(accountID: "local", agentID: owner.id,
            fact: "PRIVATE_SAVED_FACT", createdAt: base)), lifetime: .init())
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let routine = try await service.save(.init(agentID: owner.id, name: "Activity routine", prompt: "DO_NOT_REPEAT_OLD_TASK",
            trigger: .cron(expression: "@hourly", timeZoneIdentifier: "UTC"), createdAt: base), now: base)
        try await service.answerSpendGuard(.pause, agentID: owner.id, at: base)
        var chat = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000001271")!, title: "Original activity chat",
            providerID: owner.providerID, modelID: owner.modelID,
            messages: [.init(role: .user, text: "ORIGINAL_ACTIVITY_HISTORY", createdAt: base)], updatedAt: base)
        chat.agentBinding = .init(accountID: "local", agentID: owner.id)
        if addressedHistory { DirectMessageAddressing.assignMissing(in: &chat) }
        let unrelated = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000001272")!, title: "Other activity chat",
            messages: [.init(role: .user, text: "UNRELATED_ACTIVITY_HISTORY", createdAt: base)])
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([chat, unrelated])
        let model: AppModel
        if write {
            let generation = UUID(), key = LocalToolRuntime.randomSessionKey()
            let authenticator = LocalSessionAuthenticator(sessionKey: key)
            let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
                authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
            let runtime = LocalToolRuntime(workspaceStore: WorkspaceAuthorizationStore(fileURL: root.appending(path: "bookmarks.json")),
                generation: generation, sessionKey: key, helper: host)
            model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime,
                quotaFaultInjector: quotaFaultInjector)
            _ = try await runtime.workspaceStore.authorize(root)
            try await model.localToolPermissionPolicy.setChoice(.ask, for: .writeFile)
        } else { model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: quotaFaultInjector) }
        let probe = RoutineDirectProbe()
        await model.registry.register(RoutineDirectProvider(probe: probe, writeRoot: write ? root : nil, acknowledgmentGate: gate,
            acknowledgmentFails: fails, ignoresAcknowledgmentCancellation: ignoresCancellation))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        try await model.loadAllMessages(for: chat.id)
        await model.reloadAutomationDetails()
        return (root, model, routine, chat.id, probe)
    }

    private func executeFixtureSQL(_ statement: String, at root: URL) throws {
        var handle: OpaquePointer?
        try #require(sqlite3_open(root.appending(path: "conversations.sqlite3").path, &handle) == SQLITE_OK)
        defer { sqlite3_close(handle) }
        try #require(sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK)
    }

    @Test(arguments: [SpendGuardAnswer.resume, .stayPaused])
    func anActivityAnswerStartsOneHiddenConfirmationInItsOriginalChat(answer: SpendGuardAnswer) async throws {
        let (root, model, routine, id, probe) = try await pausedActivityFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let before = try #require(try await store.conversation(id: id))
        let grants = model.automationDirectBindings, groups = model.automationGroupBindings
        model.selectRoute(.conversation(UUID(uuidString: "00000000-0000-0000-0000-000000001272")!))
        await model.answerConversationSpendGuard(answer, presentation: presentation, at: acknowledgmentAt)
        try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) }
        let request = try #require(await probe.acknowledgments.first)
        expectNoDifference(request.conversationID, id)
        let text = request.messages.map(\.text).joined(separator: "\n")
        #expect(text.contains("DIRECT_PERSONA") && text.contains("ALREADY applied"))
        #expect(text.contains("Do NOT ask again") && text.contains("Do NOT edit"))
        #expect(text.contains("ORIGINAL_ACTIVITY_HISTORY"))
        #expect(!text.contains("PRIVATE_SAVED_FACT") && !text.contains("UNRELATED_ACTIVITY_HISTORY"))
        #expect(request.attachmentsByMessageID.isEmpty)
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.filter { $0.role == .user }, before.messages.filter { $0.role == .user })
        #expect(saved.messages.contains { $0.text == "ACK_SELECTED_CHOICE" && $0.role == .assistant })
        #expect(!saved.messages.contains { $0.text.contains("PRIVATE_ACTIVITY_ACK") || $0.text.contains("<system_reminder>") })
        expectNoDifference(model.automationDirectBindings, grants); expectNoDifference(model.automationGroupBindings, groups)
        let definitions = model.automations, bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        expectNoDifference(definitions.first { $0.id == routine.id }?.enabled, answer == .resume)
        await model.answerConversationSpendGuard(answer, presentation: presentation, at: acknowledgmentAt.addingTimeInterval(1))
        await model.reloadAutomationDetails()
        let acknowledgmentCount = await probe.acknowledgments.count
        expectNoDifference(acknowledgmentCount, 1)
        expectNoDifference(model.automations, definitions)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
    }

    @Test(arguments: ["busy", "rebind-cycle", "hide-cycle", "account-cycle"])
    func aQueuedActivityConfirmationWaitsWithoutRetargetingOrRevivingItsOwner(change: String) async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        model.running.insert(id)
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        let beforeCount = await probe.acknowledgments.count
        expectNoDifference(beforeCount, 0)
        let definitions = model.automations, bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        switch change {
        case "rebind-cycle":
            let index = try #require(model.conversations.firstIndex { $0.id == id }), binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = nil; model.conversations[index].agentBinding = binding
        case "hide-cycle":
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            model.conversations[index].hiddenAt = base; model.conversations[index].hiddenAt = nil
        case "account-cycle":
            await model.cancelAutoReviewApprovals(nextAccountID: "fixture-away"); model.settings.accountScope = "fixture-away"
            await model.cancelAutoReviewApprovals(nextAccountID: "local"); model.settings.accountScope = "local"
        default: break
        }
        model.running.remove(id)
        if change == "busy" { try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) } }
        else {
            // Admission registers the task synchronously before it can suspend;
            // an idle chat here proves the revoked queue did not start a turn.
            #expect(!model.isConversationWorking(id))
            let count = await probe.acknowledgments.count
            expectNoDifference(count, 0)
        }
        expectNoDifference(model.automations, definitions)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
    }

    @Test func anAcknowledgmentProviderFailureDoesNotRollBackOrReplayTheAppliedChoice() async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture(fails: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) }
        let file = root.appending(path: "automations.json"), bytes = try Data(contentsOf: file)
        let durable = try AutomationService(storeURL: file)
        let answer = await durable.spendGuardTranscriptEntries(accountID: "local").first { $0.id == presentation.transcriptEntryID }?.answer
        expectNoDifference(answer, .resume)
        #expect(model.errorMessage?.contains("Isolated acknowledgment failure") == true)
        await model.reloadAutomationDetails()
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.registry.register(RoutineDirectProvider(probe: probe))
        await reopened.reloadWorkspaceData(); await reopened.reloadAutomationDetails()
        let acknowledgmentCount = await probe.acknowledgments.count
        expectNoDifference(acknowledgmentCount, 1)
        expectNoDifference(try Data(contentsOf: file), bytes)
    }
    @Test(arguments: [SpendGuardAnswer.keep, .pause, .neverAsk])
    func originalNudgeChoicesEachConfirmExactlyTheirAlreadyAppliedSelection(answer: SpendGuardAnswer) async throws {
        let (root, model, routine, id, probe) = try await fixture(activityProbe: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        await model.runAutomationScheduleTick(at: nudgeAt)
        let nudge = try #require(model.conversationSpendGuardPresentation(id: id))
        #expect(!nudge.prompt.isPaused)
        let before = try #require(try await store.conversation(id: id))
        await model.answerConversationSpendGuard(answer, presentation: nudge, at: nudgeAt.addingTimeInterval(1))
        try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) }
        let request = try #require(await probe.acknowledgments.first)
        expectNoDifference(request.messages.last?.text, answer.modelAcknowledgmentReminder)
        #expect(!request.messages.map(\.text).joined().contains("PRIVATE_SAVED_FACT"))
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.filter { $0.role == .user }, before.messages.filter { $0.role == .user })
        #expect(saved.messages.contains { $0.role == .assistant && $0.text == "ACK_SELECTED_CHOICE" })
        expectNoDifference(model.automations.first { $0.id == routine.id }?.enabled, answer != .pause)
        expectNoDifference(model.automationDirectBindings, [])
    }

    @Test func confirmationsPreserveClickOrderEvenIfTheWallClockMovesBack() async throws {
        let (root, model, _, id, probe) = try await fixture(activityProbe: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        await model.runAutomationScheduleTick(at: nudgeAt)
        let nudge = try #require(model.conversationSpendGuardPresentation(id: id))
        model.running.insert(id)
        await model.answerConversationSpendGuard(.pause, presentation: nudge, at: nudgeAt.addingTimeInterval(1))
        let paused = try #require(model.conversationSpendGuardPresentation(id: id))
        #expect(paused.prompt.isPaused)
        await model.answerConversationSpendGuard(.resume, presentation: paused, at: nudgeAt)
        model.running.remove(id)
        try await eventually { await probe.acknowledgments.count == 2 && !model.isConversationWorking(id) }
        let requests = await probe.acknowledgments
        expectNoDifference(requests.map { $0.messages.last?.text }, [SpendGuardAnswer.pause.modelAcknowledgmentReminder,
            SpendGuardAnswer.resume.modelAcknowledgmentReminder])
        let results = await probe.acknowledgmentResults
        expectNoDifference(results, [true, true])
    }

    @Test(arguments: ["rebind-cycle", "hide-cycle", "account-cycle", "stop"])
    func aCancelledActivityConfirmationCannotPublishALateProviderResult(change: String) async throws {
        let gate = RoutineDirectGate()
        let (root, model, _, id, probe) = try await pausedActivityFixture(gate: gate, ignoresCancellation: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        try await eventually { await gate.started }
        let definitions = model.automations, bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        switch change {
        case "rebind-cycle":
            let index = try #require(model.conversations.firstIndex { $0.id == id }), binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = nil; model.conversations[index].agentBinding = binding
        case "hide-cycle":
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            model.conversations[index].hiddenAt = base; model.conversations[index].hiddenAt = nil
        case "account-cycle":
            await model.cancelAutoReviewApprovals(nextAccountID: "fixture-away"); model.settings.accountScope = "fixture-away"
            await model.cancelAutoReviewApprovals(nextAccountID: "local"); model.settings.accountScope = "local"
        default: model.selectRoute(.conversation(id)); model.cancel()
        }
        await gate.release()
        try await eventually { await probe.acknowledgmentResults.count == 1 && !model.isConversationWorking(id) }
        let results = await probe.acknowledgmentResults
        expectNoDifference(results, [false])
        let saved = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        #expect(!saved.messages.contains { $0.role == .assistant && $0.text == "ACK_SELECTED_CHOICE" })
        #expect(!saved.messages.contains { $0.role == .user && $0.text.contains("<system_reminder>") })
        #expect(!saved.messages.contains { $0.role == .assistant && $0.deliveryStatus == .streaming })
        if change == "stop" { #expect(model.errorMessage == nil) }
        expectNoDifference(model.automations, definitions)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
    }

    @Test(arguments: ["guard-write", "chat-receipt", "unavailable-provider"])
    func aFailedAnswerOrReceiptCannotStartAnAcknowledgmentAndRecoveryDoesNotReplayIt(failure: String) async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        let file = root.appending(path: "automations.json"), before = try Data(contentsOf: file)
        let backup = root.appending(path: "isolated-automations-backup.json")
        if failure == "guard-write" {
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        }
        if failure == "chat-receipt" {
            try executeFixtureSQL("CREATE TRIGGER reject_activity_ack BEFORE INSERT ON messages WHEN NEW.role='system' BEGIN SELECT RAISE(ABORT,'isolated receipt failure'); END", at: root)
        }
        if failure == "unavailable-provider" { await model.registry.register(RoutineDirectProvider(supportsTools: false, probe: probe)) }
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        try await eventually { !model.isConversationWorking(id) }
        let requests = await probe.acknowledgments, plain = await probe.plain
        expectNoDifference(requests.count, 0); expectNoDifference(plain.count, 0)
        #expect(model.errorMessage != nil)
        if failure == "guard-write" {
            expectNoDifference(try Data(contentsOf: backup), before)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
        }
        let applied = try Data(contentsOf: file)
        if failure != "guard-write" { #expect(applied != before) }
        if failure == "chat-receipt" { try executeFixtureSQL("DROP TRIGGER reject_activity_ack", at: root) }
        await model.reloadAutomationDetails()
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.registry.register(RoutineDirectProvider(probe: probe))
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        await reopened.reloadAutomationDetails()
        let after = await probe.acknowledgments
        expectNoDifference(after.count, 0)
        expectNoDifference(try Data(contentsOf: file), applied)
    }

    @Test(arguments: ["review-denied", "local-denied", "allowed"])
    func answeringAnActivityCardDoesNotApproveAnAcknowledgmentProvidersFileWrite(choice: String) async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await model.setAutoReviewEnabled(true)
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        let definitions = model.automations, bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        let review = try #require(model.pendingAutoReviewApprovals.first)
        expectNoDifference(review.action.context.conversationID, id)
        #expect(review.fence.runID != presentation.transcriptEntryID)
        let file = root.appending(path: "activity-created.txt")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Native card intents act on the chat actually visible to the human.
        model.selectRoute(.conversation(id))
        model.handleTranscriptCardIntent(choice == "review-denied" ? .rejectReview(reviewID: review.id) : .approveReview(reviewID: review.id))
        if choice != "review-denied" {
            try await eventually { !model.pendingToolApprovals.isEmpty }
            let local = try #require(model.pendingToolApprovals.first)
            expectNoDifference(local.conversationID, id)
            #expect(!FileManager.default.fileExists(atPath: file.path))
            model.resolveLocalToolApproval(id: local.id, allowed: choice == "allowed")
        }
        try await eventually { !model.isConversationWorking(id) }
        let writeResults = await probe.acknowledgmentWriteResults, writeErrors = await probe.acknowledgmentWriteErrors
        let acknowledgmentResults = await probe.acknowledgmentResults
        expectNoDifference(writeResults.map(\.isError), choice == "review-denied" ? [] : [choice != "allowed"])
        expectNoDifference(writeErrors.count, choice == "review-denied" ? 1 : 0)
        expectNoDifference(acknowledgmentResults, choice == "review-denied" ? [] : [true])
        expectNoDifference(FileManager.default.fileExists(atPath: file.path), choice == "allowed")
        if choice == "allowed" { expectNoDifference(try String(contentsOf: file, encoding: .utf8), "APPROVED_ACTIVITY_WRITE") }
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.flatMap(\.toolActivities)
            .first { $0.name == "local__write_file" }?.status, choice == "allowed" ? .succeeded : .failed)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty)
        let saved = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == review.id }
            return false
        })
        expectNoDifference(card.lifecycle, choice == "review-denied" ? .denied : .approved)
        #expect(!saved.messages.contains { $0.deliveryStatus == .streaming })
        expectNoDifference(model.automations, definitions)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
        expectNoDifference(model.automationDirectBindings, [])
    }

    @Test(arguments: ["review", "clicked-review", "local"])
    func stoppingAnActivityConfirmationRetiresItsPendingApprovalWithoutWriting(phase: String) async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let canonicalStore = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        await model.setAutoReviewEnabled(true)
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        let bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        let review = try #require(model.pendingAutoReviewApprovals.first)
        // Registration publishes the pending UI before awaiting its SQL save.
        // This test retires an existing durable card, not a cancelled pre-save
        // attempt (which must never create a new row under its revoked lease).
        try await eventually {
            guard let saved = try? await canonicalStore.conversation(id: id) else { return false }
            return saved.messages.flatMap(\.transcriptCards).contains {
                if case .autoReview(let value) = $0.payload {
                    return value.reviewID == review.id && $0.lifecycle == .waiting
                }
                return false
            }
        }
        model.selectRoute(.conversation(id))
        var local: ToolApprovalRequest?
        if phase == "local" {
            model.handleTranscriptCardIntent(.approveReview(reviewID: review.id))
            try await eventually { !model.pendingToolApprovals.isEmpty }
            local = try #require(model.pendingToolApprovals.first)
            // The local request can appear before the review action's final
            // save. This branch stops after that separate approval has become
            // durable; the interrupted-save race is covered below.
            try await eventually {
                guard let saved = try? await canonicalStore.conversation(id: id) else { return false }
                return saved.messages.flatMap(\.transcriptCards).contains {
                    if case .autoReview(let value) = $0.payload {
                        return value.reviewID == review.id && $0.lifecycle == .approved
                    }
                    return false
                }
            }
        }
        if phase == "clicked-review" {
            // The human handler captures the old execution before its Task
            // starts; Stop must not let that task acquire a fresh authority.
            model.handleTranscriptCardIntent(.approveReview(reviewID: review.id))
        }
        model.cancel()
        if let local { model.resolveLocalToolApproval(id: local.id, allowed: true) }
        else { model.handleTranscriptCardIntent(.approveReview(reviewID: review.id)) }
        try await eventually { !model.isConversationWorking(id) && model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "activity-created.txt").path))
        let saved = try #require(try await canonicalStore.conversation(id: id))
        #expect(!saved.messages.contains { $0.deliveryStatus == .streaming })
        let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == review.id }
            return false
        })
        expectNoDifference(card.lifecycle, phase == "local" ? .approved : .cancelled)
        let requests = await probe.acknowledgments.count
        expectNoDifference(requests, 1)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
    }

    @Test func stoppingAnActivityConfirmationRetiresAnAdmittedReviewWhoseCompletionDidNotSave() async throws {
        let (root, model, _, id, probe) = try await pausedActivityFixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let canonicalStore = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        await model.setAutoReviewEnabled(true)
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.resume, presentation: presentation, at: acknowledgmentAt)
        let bytes = try Data(contentsOf: root.appending(path: "automations.json"))
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        let review = try #require(model.pendingAutoReviewApprovals.first)
        try await eventually {
            guard let saved = try? await canonicalStore.conversation(id: id) else { return false }
            return saved.messages.flatMap(\.transcriptCards).contains {
                if case .autoReview(let value) = $0.payload {
                    return value.reviewID == review.id && $0.lifecycle == .waiting
                }
                return false
            }
        }
        // Reject only this isolated database's final approved-card write.
        // Broker approval can already have admitted the local confirmation,
        // while the durable review card still says running.
        try executeFixtureSQL("CREATE TRIGGER reject_approved_activity_card BEFORE INSERT ON messages WHEN NEW.transcript_cards_json LIKE '%\"lifecycle\":\"approved\"%' BEGIN SELECT RAISE(ABORT,'isolated approved-card failure'); END", at: root)
        model.selectRoute(.conversation(id))
        model.handleTranscriptCardIntent(.approveReview(reviewID: review.id))
        try await eventually {
            !model.pendingToolApprovals.isEmpty && model.pendingAutoReviewApprovals.isEmpty && model.errorMessage != nil
        }
        let local = try #require(model.pendingToolApprovals.first)
        let before = try #require(try await canonicalStore.conversation(id: id))
        let beforeCard = try #require(before.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == review.id }
            return false
        })
        expectNoDifference(beforeCard.lifecycle, .running)
        model.cancel()
        model.resolveLocalToolApproval(id: local.id, allowed: true)
        try await eventually { !model.isConversationWorking(id) && model.pendingToolApprovals.isEmpty }
        let saved = try #require(try await canonicalStore.conversation(id: id))
        let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == review.id }
            return false
        })
        expectNoDifference(card.lifecycle, .cancelled)
        let visibleCard = try #require(model.conversations.first { $0.id == id }?.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == review.id }
            return false
        })
        expectNoDifference(visibleCard.lifecycle, .cancelled)
        #expect(!saved.messages.contains { $0.deliveryStatus == .streaming })
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "activity-created.txt").path))
        let requests = await probe.acknowledgments.count
        expectNoDifference(requests, 1)
        expectNoDifference(try Data(contentsOf: root.appending(path: "automations.json")), bytes)
    }

    @Test func anActivityConfirmationWaitsForARealPendingQuestionAndItsHumanReplyTurn() async throws {
        let (root, model, routine, id, probe) = try await fixture(question: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: routine, id: id)
        await model.runAutomationNow(id: routine.id)
        let row = try #require(model.conversations.first { $0.id == id }?.messages.first { $0.transcriptCards.contains { $0.directQuestion != nil } })
        let card = try #require(row.transcriptCards.first { $0.directQuestion != nil })
        let (_, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        await model.runAutomationScheduleTick(at: nudgeAt)
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        await model.answerConversationSpendGuard(.keep, presentation: presentation, at: nudgeAt.addingTimeInterval(1))
        let pending = await probe.acknowledgments.count
        expectNoDifference(pending, 0)
        #expect(model.canAnswerDirectQuestion(conversationID: id, messageID: row.id, cardID: card.id))
        await model.directQuestionAnswered(conversationID: id, messageID: row.id, cardID: card.id, answer: .option(0))
        try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) }
        let acknowledgment = try #require(await probe.acknowledgments.first)
        #expect(acknowledgment.messages.contains { $0.role == .user && $0.text == "Inspect only" })
        expectNoDifference(acknowledgment.messages.last?.text, SpendGuardAnswer.keep.modelAcknowledgmentReminder)
    }

    @Test(arguments: [SpendGuardAnswer.resume, .stayPaused],
        ["stop", "binding-ABA", "hidden-ABA", "rename"].flatMap { mutation in
            ["before-tool", "approval", "quota"].flatMap { stage in [false, true].map { (mutation, stage, $0) } }
        })
    func activityNotificationSettingsKeepAppliedHumanChoice(answer: SpendGuardAnswer,
        scenario: (mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseActivityNotificationSettings(answer: answer, scenario: scenario)
    }

    @Test(arguments: [SpendGuardAnswer.resume, .stayPaused], [false, true])
    func acceptedActivitySettingsReviewSurvivesBlockedCardSave(answer: SpendGuardAnswer, enabled: Bool) async throws {
        try await exerciseActivityNotificationSettings(answer: answer, scenario: ("stop", "quota", enabled), lockApprovedCardSave: true)
    }

    private func activitySettingsReview(_ model: AppModel, id: UUID, store: ConversationStore,
        after oldID: String? = nil) async throws -> PendingApproval {
        try await eventually { model.pendingAutoReviewApprovals.contains { $0.id != oldID } }
        let pending = try #require(model.pendingAutoReviewApprovals.first { $0.id != oldID })
        expectNoDifference(pending.action.context.conversationID, id)
        expectNoDifference(pending.action.context.metadata["tool"], "update_state")
        expectNoDifference(pending.action.context.metadata["agentStateTarget"], "settings")
        expectNoDifference(pending.action.context.metadata["agentSidebarConversationID"], nil)
        try await eventually {
            guard let canonical = try? await store.conversation(id: id) else { return false }
            return canonical.messages.contains { $0.id == pending.fence.runID && $0.toolActivities.contains {
                $0.id.rawValue == pending.action.context.toolCallID && $0.status == .running
            } } && canonical.messages.flatMap(\.transcriptCards).contains {
                if case .autoReview(let value) = $0.payload { return value.reviewID == pending.id && $0.lifecycle == .waiting }
                return false
            }
        }
        return pending
    }

    private func exerciseActivityNotificationSettings(answer: SpendGuardAnswer,
        scenario: (mutation: String, stage: String, enabled: Bool), lockApprovedCardSave: Bool = false) async throws {
        let (mutation, stage, enabled) = scenario
        let revoked = mutation != "rename"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-activity-settings-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root), gate = RoutineDirectGate()
        defer { barrier.open(); Task { await gate.release() }; try? FileManager.default.removeItem(at: root) }
        let (_, model, routine, id, _) = try await pausedActivityFixture(root: root, addressedHistory: true,
            quotaFaultInjector: { try barrier.inject($0) })
        var initial = try #require(model.agents.first { $0.id == routine.agentID })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        await model.setAutoReviewEnabled(true)
        await model.setAutoReviewRules(allow: ["update_state"], ask: [])
        let probe = RoutineSettingsProbe()
        await model.registry.register(ActivitySettingsProvider(enabled: enabled, answer: answer, probe: probe,
            gate: stage == "before-tool" ? gate : nil))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = try #require(try await store.conversation(id: id))
        let unrelated = try await store.load().filter { $0.id != id }
        let grants = model.automationDirectBindings, groupGrants = model.automationGroupBindings
        let presentation = try #require(model.conversationSpendGuardPresentation(id: id))
        #expect(presentation.prompt.isPaused)
        model.selection = id; model.route = .conversation(id)
        let hold = lockApprovedCardSave ? try SidebarApprovalWriteHold(databaseURL: root.appending(path: "conversations.sqlite3")) : nil
        defer { hold?.close() }
        var protectedReviewID: String?
        let subscription = hold.map { hold in
            model.$conversations.sink { chats in
                guard let protectedReviewID, chats.flatMap(\.messages).flatMap(\.transcriptCards).contains(where: {
                    guard $0.lifecycle == .approved, case .autoReview(let value) = $0.payload else { return false }
                    return value.reviewID == protectedReviewID
                }) else { return }
                do { try hold.hold() } catch { Issue.record(error) }
            }
        }
        defer { subscription?.cancel() }

        await model.answerConversationSpendGuard(answer, presentation: presentation, at: acknowledgmentAt)
        var approval: PendingApproval?
        if stage == "before-tool" {
            try await eventually { await gate.started }
            #expect(model.pendingAutoReviewApprovals.isEmpty)
        } else { approval = try await activitySettingsReview(model, id: id, store: store) }
        let answered = try #require(try await store.conversation(id: id))
        let prompt = try #require(answered.messages.first { $0.id == presentation.transcriptEntryID })
        let receipt = try #require(answered.messages.first { message in
            message.transcriptCards.contains {
                if case .widget(let widget) = $0.payload, let activity = widget.automationActivity {
                    return activity.entryID == presentation.transcriptEntryID && activity.isAcknowledgment
                }
                return false
            }
        })
        for row in [prompt, receipt] {
            let card = try #require(row.transcriptCards.first)
            expectNoDifference(card.lifecycle, .succeeded)
            guard case .widget(let widget) = card.payload else { Issue.record("Missing native activity widget"); return }
            let activity = try #require(widget.automationActivity)
            expectNoDifference(activity.answer?.rawValue, answer.rawValue)
            expectNoDifference(activity.binding, original.agentBinding)
        }
        let run = try #require(answered.messages.first { $0.deliveryStatus == .streaming })
        #expect(run.id != prompt.id && run.id != receipt.id)
        if let approval { expectNoDifference(approval.fence.runID, run.id) }
        let definitions = model.automations
        expectNoDifference(definitions.first { $0.id == routine.id }?.enabled, answer == .resume)
        let automationURL = root.appending(path: "automations.json")
        let acceptedBytes = try Data(contentsOf: automationURL)
        struct ActivityState: Decodable { let spendGuardTranscriptEntries: [AutomationSpendGuardTranscriptEntry] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let entries = try decoder.decode(ActivityState.self, from: acceptedBytes).spendGuardTranscriptEntries
        let entry = try #require(entries.first { $0.id == presentation.transcriptEntryID })
        expectNoDifference(entry.acknowledgmentID, receipt.id)
        expectNoDifference(entry.cardID, presentation.prompt.id)
        expectNoDifference(entry.accountID, "local"); expectNoDifference(entry.agentID, routine.agentID)
        expectNoDifference(entry.conversationID, id); expectNoDifference(entry.answer, answer)
        expectNoDifference(entry.answeredAt, acknowledgmentAt)

        if stage == "quota" {
            let pending = try #require(approval)
            protectedReviewID = pending.id
            barrier.arm(agentID: routine.agentID)
            model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
            try await eventually { barrier.isWaiting }
            if let hold {
                try #require(hold.isHolding)
                let durable = try #require(try hold.reviewCard(pending.id))
                expectNoDifference(durable.lifecycle, .running)
            }
        }
        switch mutation {
        case "stop": model.cancel()
        case "binding-ABA":
            let ci = try #require(model.conversations.firstIndex { $0.id == id })
            let binding = model.conversations[ci].agentBinding
            model.conversations[ci].agentBinding = nil; model.conversations[ci].agentBinding = binding
        case "hidden-ABA":
            let ci = try #require(model.conversations.firstIndex { $0.id == id })
            model.conversations[ci].hiddenAt = base; model.conversations[ci].hiddenAt = nil
        default: model.renameConversation(id: id, title: "Renamed activity history")
        }
        hold?.release()
        await gate.release()
        if stage == "before-tool" {
            if revoked {
                try await eventually { await probe.results.count == 1 }
                #expect(model.pendingAutoReviewApprovals.isEmpty)
            } else { approval = try await activitySettingsReview(model, id: id, store: store) }
        }
        if stage == "approval", revoked, let approval {
            let deadline = ContinuousClock.now + .seconds(2)
            while model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!model.pendingAutoReviewApprovals.contains(approval))
        }
        if stage != "quota", let approval, model.pendingAutoReviewApprovals.contains(approval) {
            // A failing baseline is cleaned up only after recording the leak.
            model.handleTranscriptCardIntent(revoked ? .rejectReview(reviewID: approval.id) : .approveReview(reviewID: approval.id))
        }
        barrier.open()
        try await eventually { await probe.results.count == 1 && !model.isConversationWorking(id) }
        let results = await probe.results
        expectNoDifference(results, [!revoked]); expectNoDifference(barrier.timedOut, false)
        let settled = try #require(try await store.conversation(id: id))
        let anchor = try #require(settled.messages.first { $0.id == run.id })
        expectNoDifference(anchor.deliveryStatus, revoked ? .cancelled : .succeeded)
        expectNoDifference(anchor.transcriptCards, [])
        var oldReviewRow: ChatMessage?
        if let approval {
            let row = try #require(settled.messages.first { $0.transcriptCards.contains {
                if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
            } })
            let card = try #require(row.transcriptCards.first)
            expectNoDifference(card.lifecycle, revoked && stage == "approval" ? .cancelled : .approved)
            oldReviewRow = row
        }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let current = try #require(await agents.profile(id: routine.agentID))
        expectNoDifference(current.notifyOnAgentUpdates, revoked ? !enabled : enabled)
        let preserved = original.messages.filter { $0.role == .user } + [prompt, receipt, anchor] + [oldReviewRow].compactMap { $0 }
        for row in preserved { expectNoDifference(settled.messages.first { $0.id == row.id }, row) }
        expectNoDifference(model.automations, definitions)
        expectNoDifference(try Data(contentsOf: automationURL), acceptedBytes)

        // The original applied choice cannot be replayed into new inference.
        await model.answerConversationSpendGuard(answer, presentation: presentation, at: acknowledgmentAt.addingTimeInterval(1))
        let noReplay = await probe.requests
        expectNoDifference(noReplay.count, 1)
        model.selection = id; model.route = .conversation(id)
        await model.refreshModels()
        #expect(model.selectedConversationConfigurationError == nil)
        model.draft = "FRESH_ACTIVITY_SETTINGS_REQUEST"; model.send()
        let fresh = try await activitySettingsReview(model, id: id, store: store, after: approval?.id)
        #expect(fresh.fence.runID != run.id && fresh.id != approval?.id)
        if let approval { model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id)) }
        #expect(model.pendingAutoReviewApprovals.contains(fresh))
        model.handleTranscriptCardIntent(.approveReview(reviewID: fresh.id))
        try await eventually { await probe.results.count == 2 && !model.isConversationWorking(id) }
        let finalResults = await probe.results
        expectNoDifference(finalResults, [!revoked, true])
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty)
        let saved = try #require(try await store.conversation(id: id))
        for row in preserved { expectNoDifference(saved.messages.first { $0.id == row.id }, row) }
        expectNoDifference(saved.agentBinding, original.agentBinding)
        expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == "FRESH_ACTIVITY_SETTINGS_REQUEST" }.count, 1)
        #expect(!saved.messages.contains { $0.text.contains("PRIVATE_ACTIVITY_SETTINGS_DRAFT") || $0.text.contains("<system_reminder>") })
        let freshCard = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == fresh.id }; return false
        })
        expectNoDifference(freshCard.lifecycle, .approved)
        let reopened = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try #require(await reopened.profile(id: routine.agentID)), snapshot = await reopened.currentSnapshot()
        expectNoDifference(owner.notifyOnAgentUpdates, enabled); expectNoDifference(owner.instructions, initial.instructions)
        expectNoDifference(snapshot.sidebarVisibility, [])
        let savedUnrelated = try await store.load().filter { $0.id != id }
        expectNoDifference(savedUnrelated, unrelated)
        expectNoDifference(model.automations, definitions); expectNoDifference(try Data(contentsOf: automationURL), acceptedBytes)
        expectNoDifference(model.automationDirectBindings, grants); expectNoDifference(model.automationGroupBindings, groupGrants)
        expectNoDifference(model.agentMessages, []); #expect(model.runningGroups.isEmpty)
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        #expect(requests.allSatisfy { $0.conversationID == id && $0.messages.first?.text.contains("DIRECT_PERSONA") == true })
        #expect(requests.allSatisfy { !$0.messages.contains { $0.text.contains("UNRELATED_ACTIVITY_HISTORY") || $0.text.contains("DO_NOT_REPEAT_OLD_TASK") } })
        let acknowledgment = try #require(requests.first)
        #expect(acknowledgment.messages.contains { $0.text == "ORIGINAL_ACTIVITY_HISTORY" })
        #expect(!acknowledgment.messages.contains { $0.text.contains("PRIVATE_SAVED_FACT") })
        #expect(acknowledgment.attachmentsByMessageID.isEmpty)
        expectNoDifference(acknowledgment.messages.last?.text, answer.modelAcknowledgmentReminder)
        #expect(requests.last?.messages.contains { $0.role == .system && $0.text.contains("host-bound automation activity answer") } == false)
        let ledger = try StorageQuotaLedger.live(dataRoot: root), usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)],
          [("before-tool", false), ("before-tool", true), ("approval", false), ("approval", true), ("quota", false), ("quota", true)])
    func routineNotificationSettingsKeepOriginalOrigin(admission: (manual: Bool, revoked: Bool),
                                                       timing: (stage: String, enabled: Bool)) async throws {
        try await exerciseRoutineNotificationSettings(manual: admission.manual,
            mutation: admission.revoked ? "binding-aba" : "rename", timing: timing)
    }

    @Test(arguments: [false, true],
          ["stop", "enabled-aba", "definition-aba", "unrelated-routine"].flatMap { mutation in
              (mutation == "definition-aba" ? ["before-tool", "approval"] : ["before-tool", "approval", "quota"]).flatMap { stage in
                  [false, true].map { (mutation, stage, $0) }
              }
          })
    func routineNotificationSettingsRespectTaskLifetime(manual: Bool,
                                                        scenario: (mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseRoutineNotificationSettings(manual: manual, mutation: scenario.mutation,
            timing: (scenario.stage, scenario.enabled))
    }

    @Test(arguments: [false, true], ["peer", "group"].flatMap { route in
        ["stop", "rename"].flatMap { mutation in
            ["before-tool", "approval", "quota"].flatMap { stage in
                [false, true].map { (route, mutation, stage, $0) }
            }
        }
    })
    func delegatedRoutineNotificationSettingsKeepParentLifetime(manual: Bool,
        scenario: (route: String, mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseRoutineNotificationSettings(manual: manual, mutation: scenario.mutation,
            timing: (scenario.stage, scenario.enabled), delegation: scenario.route)
    }

    @Test(arguments: [false, true], ["self", "peer", "group"].flatMap { route in
        ["stop", "rename"].flatMap { mutation in
            [false, true].map { (route, mutation, $0) }
        }
    })
    func routineSettingsCardSaveKeepsOriginalLifetime(manual: Bool,
        scenario: (route: String, mutation: String, enabled: Bool)) async throws {
        try await exerciseRoutineNotificationSettings(manual: manual, mutation: scenario.mutation,
            timing: ("card-save", scenario.enabled), delegation: scenario.route == "self" ? nil : scenario.route)
    }

    private func editRoutinePrompt(_ model: AppModel, automationID: UUID, prompt: String) async throws {
        let current = try #require(model.automations.first { $0.id == automationID })
        let session = try #require(model.beginAutomationEdit(current))
        defer { model.endAutomationEdit(session) }
        var draft = RoutineEditDraft(current); draft.prompt = prompt
        try await model.saveAutomationEdit(session, draft: draft)
    }

    private func exerciseRoutineNotificationSettings(manual: Bool, mutation: String,
                                                      timing: (stage: String, enabled: Bool), delegation: String? = nil) async throws {
        let (stage, enabled) = timing
        let revoked = !["rename", "unrelated-routine"].contains(mutation)
        let changesDefinition = mutation == "enabled-aba" || mutation == "definition-aba"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-routine-settings-origin-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root)
        let gate = RoutineDirectGate()
        defer { barrier.open(); Task { await gate.release() }; try? FileManager.default.removeItem(at: root) }
        let (_, model, automation, id, _) = try await fixture(peer: delegation != nil, addressedHistory: true, root: root,
            quotaFaultInjector: { try barrier.inject($0) })
        let targetAgentID = try #require(delegation == nil ? automation.agentID : model.agents.first { $0.id != automation.agentID }?.id)
        var initial = try #require(model.agents.first { $0.id == targetAgentID })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        try await approve(model, automation: automation, id: id)
        let peerChatID: UUID?, delegatedRecipientID: UUID?, originalOwner: AgentProfile?
        if let delegation {
            peerChatID = try #require(await model.addConversation(agentID: targetAgentID))
            if delegation == "group" {
                #expect(await model.createGroup(name: "Routine delegated settings", summary: "", memberIDs: [automation.agentID, targetAgentID]))
                delegatedRecipientID = try #require(model.groups.first { $0.name == "Routine delegated settings" }?.id)
            } else { delegatedRecipientID = targetAgentID }
            let service = try AgentService(storeURL: root.appending(path: "agents.json"))
            originalOwner = await service.profile(id: automation.agentID)
        } else { peerChatID = nil; delegatedRecipientID = nil; originalOwner = nil }
        let unrelatedRoutineID: UUID?
        if mutation == "unrelated-routine" {
            await model.createAutomation(agentID: automation.agentID, name: "Unrelated routine",
                prompt: "UNRELATED_ROUTINE_TASK", trigger: .cron(expression: "@hourly", timeZoneIdentifier: "UTC"))
            let other = try #require(model.automations.first { $0.id != automation.id })
            await model.setAutomationEnabled(id: other.id, enabled: false)
            unrelatedRoutineID = other.id
        } else { unrelatedRoutineID = nil }
        let probe = RoutineSettingsProbe()
        await model.registry.register(RoutineSettingsProvider(enabled: enabled, probe: probe,
            gate: stage == "before-tool" ? gate : nil, delegatedRecipientID: delegatedRecipientID))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let before = try #require(try await store.conversation(id: id))
        let unrelated = try await store.load().filter { $0.id != id && $0.id != peerChatID }
        let hold = stage == "card-save" ? try SidebarApprovalWriteHold(databaseURL: root.appending(path: "conversations.sqlite3")) : nil
        defer { hold?.close() }
        let subscription = hold.map { hold in
            model.$pendingAutoReviewApprovals.sink { requests in
                guard requests.contains(where: {
                    $0.action.context.conversationID == id && $0.action.context.metadata["agentStateTarget"] == "settings"
                }) else { return }
                do { try hold.hold() } catch { Issue.record(error) }
            }
        }
        defer { subscription?.cancel() }
        let consent = model.automationDirectBindings
        var oldApproval: PendingApproval?
        var runIDs: [UUID] = []
        for fresh in [false, true] {
            model.selection = id; model.route = .conversation(id)
            if fresh, changesDefinition {
                let current = try #require(model.automations.first { $0.id == automation.id })
                expectNoDifference(current.name, automation.name)
                expectNoDifference(current.prompt, automation.prompt)
                expectNoDifference(current.enabled, automation.enabled)
                #expect(current.revision > automation.revision)
                // Restoring the definition still requires new human consent.
                // The stale binding must fail before any provider/tool request.
                let due = try #require(current.nextRunAt)
                if manual { await model.runAutomationNow(id: automation.id) }
                else { await model.runAutomationScheduleTick(at: due) }
                let requests = await probe.requests
                expectNoDifference(requests.count, 1)
                #expect(!model.isConversationWorking(id) && model.pendingAutoReviewApprovals.isEmpty)
                let refreshed = try #require(model.automations.first { $0.id == automation.id })
                try await approve(model, automation: refreshed, id: id)
            }
            let due = try #require(model.automations.first { $0.id == automation.id }?.nextRunAt)
            let work = Task {
                if manual { await model.runAutomationNow(id: automation.id) }
                else { await model.runAutomationScheduleTick(at: due) }
            }
            defer { work.cancel() }
            var parentApproval: PendingApproval?
            if delegation != nil {
                try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "SendToAgent" } }
                let current = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "SendToAgent" })
                expectNoDifference(current.fence.runID, try currentRun(in: root, automationID: automation.id).id)
                parentApproval = current
                model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
            }
            var approval: PendingApproval?
            if !fresh && stage == "before-tool" {
                try await eventually { await gate.started }
                #expect(model.pendingAutoReviewApprovals.isEmpty)
            } else {
                try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" } }
                approval = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" })
            }
            if let parentApproval, let approval {
                #expect(approval.fence.runID != parentApproval.fence.runID)
                expectNoDifference(approval.action.context.conversationID, id)
            }
            if stage == "approval", let approval {
                // Pending publication precedes its asynchronous native save.
                // This phase mutates only after that exact card is durable;
                // the separate card-save phase covers cancellation before it.
                try await eventually {
                    guard let saved = try? await store.conversation(id: id) else { return false }
                    return saved.messages.flatMap(\.transcriptCards).contains {
                        if case .autoReview(let value) = $0.payload {
                            return value.reviewID == approval.id && $0.lifecycle == .waiting
                        }
                        return false
                    }
                }
            }
            if !fresh, let hold {
                let current = try #require(approval)
                try #require(hold.isHolding)
                #expect(try !hold.containsReview(current.id))
                let card = try #require(model.conversations.first { $0.id == id }?.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == current.id }; return false
                })
                expectNoDifference(card.lifecycle, .waiting)
            }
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
                    barrier.arm(agentID: targetAgentID)
                    model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
                    try await eventually { barrier.isWaiting }
                }
                switch mutation {
                case "binding-aba":
                    let index = try #require(model.conversations.firstIndex { $0.id == id })
                    let binding = model.conversations[index].agentBinding
                    model.conversations[index].agentBinding = nil
                    model.conversations[index].agentBinding = binding
                case "stop": model.cancel()
                case "enabled-aba":
                    await model.setAutomationEnabled(id: automation.id, enabled: false)
                    await model.setAutomationEnabled(id: automation.id, enabled: true)
                case "definition-aba":
                    try await editRoutinePrompt(model, automationID: automation.id, prompt: "CHANGED_ROUTINE_TASK")
                    try await editRoutinePrompt(model, automationID: automation.id, prompt: automation.prompt)
                case "unrelated-routine":
                    let other = try #require(unrelatedRoutineID)
                    await model.setAutomationEnabled(id: other, enabled: true)
                    await model.setAutomationEnabled(id: other, enabled: false)
                default: model.renameConversation(id: id, title: "Rename during routine settings")
                }
                hold?.release()
                await gate.release()
                if stage == "before-tool" {
                    if revoked {
                        let deadline = ContinuousClock.now + .seconds(2)
                        while model.running.contains(id), model.pendingAutoReviewApprovals.isEmpty, ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(5))
                        }
                        #expect(model.pendingAutoReviewApprovals.isEmpty)
                        approval = model.pendingAutoReviewApprovals.first
                    } else {
                        try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" } }
                        approval = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" })
                    }
                    oldApproval = approval
                }
                if ["approval", "card-save"].contains(stage), revoked, let approval {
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
            await work.value
            try await eventually { await probe.results.count == (fresh ? 2 : 1) }
            #expect(!model.isConversationWorking(id) && model.pendingAutoReviewApprovals.isEmpty)
            let results = await probe.results
            expectNoDifference(results, fresh ? [!revoked, true] : [!revoked])
            expectNoDifference(barrier.timedOut, false)
            let run = try currentRun(in: root, automationID: automation.id)
            runIDs.append(run.id)
            expectNoDifference(run.trigger, manual ? .manual : .schedule)
            if fresh || !revoked { expectNoDifference(run.status, .ok) }
            else { #expect(run.status != .ok) }
            var saved = try #require(try await store.conversation(id: id))
            if !fresh, revoked, stage == "approval", let approval {
                // Native cancellation can persist asynchronously. Wait for the
                // exact card's durable terminal state, not just an empty UI list.
                let deadline = ContinuousClock.now + .seconds(2)
                while !saved.messages.flatMap(\.transcriptCards).contains(where: {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id && $0.lifecycle == .cancelled }
                    return false
                }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                    saved = try #require(try await store.conversation(id: id))
                }
            }
            expectNoDifference(saved.agentBinding, before.agentBinding)
            if let parentApproval {
                let parentCard = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == parentApproval.id }; return false
                })
                expectNoDifference(parentCard.lifecycle, .approved)
            }
            if !fresh, revoked {
                let anchor = try #require(saved.messages.first { $0.id == run.id })
                let timeline = try #require(anchor.transcriptCards.first { $0.id == run.id })
                if mutation == "binding-aba" {
                    // Revoking one proposal can fail the run without stopping
                    // its host task. Both results must be durably terminal.
                    #expect([.failed, .cancelled].contains(anchor.deliveryStatus))
                    #expect([.failed, .cancelled].contains(timeline.lifecycle))
                } else if delegation != nil {
                    // Delegation already posted successfully. Preserve that
                    // delivery result while cancelling the unfinished run.
                    #expect([.succeeded, .cancelled].contains(anchor.deliveryStatus))
                    expectNoDifference(timeline.lifecycle, .cancelled)
                } else {
                    expectNoDifference(anchor.deliveryStatus, .cancelled)
                    expectNoDifference(timeline.lifecycle, .cancelled)
                }
            }
            if let approval {
                let card = saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                }
                if !fresh, revoked, stage == "card-save" {
                    // An unpublished card may stay absent. Any durable card
                    // must be terminal; retirement must not add new content.
                    if let card { expectNoDifference(card.lifecycle, .cancelled) }
                    let visible = try #require(model.conversations.first { $0.id == id }?.messages.flatMap(\.transcriptCards).first {
                        if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
                    })
                    expectNoDifference(visible.lifecycle, .cancelled)
                    expectNoDifference(model.directManagementApproval(card: visible, conversationID: id), nil)
                } else {
                    let card = try #require(card)
                    expectNoDifference(card.lifecycle, !fresh && revoked && stage == "approval" ? .cancelled : .approved)
                }
            }
            for message in before.messages {
                expectNoDifference(saved.messages.first { $0.id == message.id }, message)
            }
            #expect(!saved.messages.contains { $0.role == .user && $0.text.contains("DIRECT_ROUTINE_TASK") })
            let durable = try AgentService(storeURL: root.appending(path: "agents.json"))
            let owner = try #require(await durable.profile(id: targetAgentID))
            expectNoDifference(owner.notifyOnAgentUpdates, !fresh && revoked ? !enabled : enabled)
            expectNoDifference(owner.instructions, initial.instructions)
            if let originalOwner {
                let parent = await durable.profile(id: automation.agentID)
                expectNoDifference(parent, originalOwner)
            }
            let snapshot = await durable.currentSnapshot()
            expectNoDifference(snapshot.sidebarVisibility, [])
        }
        expectNoDifference(Set(runIDs).count, 2)
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        if delegation == nil {
            #expect(requests.allSatisfy { $0.conversationID == id && !$0.messages.contains { $0.text.contains("UNRELATED_PRIVATE_HISTORY") } })
        } else {
            #expect(requests.allSatisfy { !$0.messages.contains { $0.text.contains("REVIEWED_HISTORY") || $0.text.contains("UNRELATED_PRIVATE_HISTORY") || $0.text.contains("PRIVATE_SAVED_FACT") || $0.text.contains("PRIVATE_PEER_FACT") } })
            if delegation == "group" { #expect(requests.allSatisfy { $0.conversationID == delegatedRecipientID }) }
            #expect(model.runningGroups.isEmpty)
            let task = "Change your own notifications: DELEGATED_ROUTINE_SETTINGS_TASK"
            if delegation == "group", let groupID = delegatedRecipientID {
                expectNoDifference(model.groupMessages[groupID, default: []].filter {
                    $0.senderID == automation.agentID && $0.text == task
                }.count, 2)
            } else {
                expectNoDifference(model.agentMessages.filter {
                    $0.senderID == automation.agentID && $0.recipientID == targetAgentID && $0.text == task
                }.count, 2)
            }
        }
        if changesDefinition {
            let replacement = try #require(model.automationDirectBindings.first { $0.automationID == automation.id })
            #expect(replacement.id != consent.first?.id)
            expectNoDifference(replacement.agentID, automation.agentID)
            expectNoDifference(replacement.conversationID, id)
        } else { expectNoDifference(model.automationDirectBindings, consent) }
        if let unrelatedRoutineID {
            expectNoDifference(model.automationHistory[unrelatedRoutineID] ?? [], [])
        }
        if stage == "card-save", revoked, let oldApproval {
            let final = try #require(try await store.conversation(id: id))
            let oldCards = final.messages.flatMap(\.transcriptCards).filter {
                if case .autoReview(let value) = $0.payload { return value.reviewID == oldApproval.id }; return false
            }
            #expect(oldCards.count <= 1)
            #expect(oldCards.allSatisfy { $0.lifecycle == .cancelled })
        }
        for chat in unrelated {
            let saved = try await store.conversation(id: chat.id)
            expectNoDifference(saved, chat)
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test(arguments: [false, true], ["stop", "account", "hidden", "rebind", "persona", "reasoning"])
    func lateRoutineReactionCannotReviveAfterAuthorityChanges(manual: Bool, change: String) async throws {
        let gate = RoutineDirectGate()
        let (root, model, automation, id, probe) = try await fixture(gate: gate, reacts: true, ignoresReactionCancellation: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = try #require(try await store.conversation(id: id)?.messages.first { $0.text == "REVIEWED_HISTORY" })
        let due = try #require(model.automations.first { $0.id == automation.id }?.nextRunAt)
        let work = Task {
            if manual { await model.runAutomationNow(id: automation.id) }
            else { await model.runAutomationScheduleTick(at: due) }
        }
        try await eventually { await gate.started }
        let index = try #require(model.conversations.firstIndex { $0.id == id })
        switch change {
        case "stop": model.cancel()
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "another-account")
        case "hidden":
            model.conversations[index].hiddenAt = Date(timeIntervalSince1970: 1_000)
            model.conversations[index].hiddenAt = nil
        case "rebind":
            let binding = model.conversations[index].agentBinding
            model.conversations[index].agentBinding = nil
            model.conversations[index].agentBinding = binding
        case "persona":
            let profile = try #require(model.agents.first { $0.id == automation.agentID })
            var edited = profile; edited.instructions = "REVOKED_PERSONA"
            #expect(await model.updateAgent(edited))
            #expect(await model.updateAgent(profile))
        default:
            let effort = model.conversations[index].reasoningEffort
            model.conversations[index].reasoningEffort = effort == .high ? .low : .high
            model.conversations[index].reasoningEffort = effort
        }
        await gate.release()
        await work.value
        let attempts = await probe.reactionAttempts
        expectNoDifference(attempts, 1)
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.first { $0.id == original.id }, original)
        for chat in try await store.load() {
            for message in chat.messages { expectNoDifference(message.reactions, []) }
        }
        #expect(!model.running.contains(id))
    }

    @Test(arguments: [false, true], [false, true]) func reviewedRoutineReactionSavesOnlyOriginalHumanTarget(manual: Bool, navigates: Bool) async throws {
        let gate = RoutineDirectGate()
        let (root, model, automation, id, probe) = try await fixture(gate: gate, reacts: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let before = try #require(try await store.conversation(id: id))
        let original = try #require(before.messages.first { $0.text == "REVIEWED_HISTORY" })
        let binding = try #require(before.agentBinding)
        let unrelated = try await store.load().filter { $0.id != id }
        let due = try #require(model.automations.first { $0.id == automation.id }?.nextRunAt)
        let work = Task {
            if manual { await model.runAutomationNow(id: automation.id) }
            else { await model.runAutomationScheduleTick(at: due) }
        }
        try await eventually { await gate.started }
        if navigates { model.addConversation() }
        await gate.release()
        await work.value
        let results = await probe.reactionResults
        expectNoDifference(results.count, 1)
        #expect(try #require(results.first).isError == false)
        let saved = try #require(try await store.conversation(id: id))
        var expected = original
        expected.reactions = [.init(emoji: "👍", actorID: "agent:\(binding.agentID.uuidString)")]
        expectNoDifference(saved.messages.first { $0.id == original.id }, expected)
        for chat in unrelated {
            let after = try await store.conversation(id: chat.id)
            expectNoDifference(after, chat)
        }
        #expect(!saved.messages.contains { $0.text.contains("PRIVATE_ASSISTANT_TEXT") })
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .ok)
        expectNoDifference(model.automationHistory[automation.id]?.first?.trigger, manual ? .manual : .schedule)
        #expect(!model.running.contains(id))
    }

    @Test(arguments: [false, true]) func reviewedRoutineUsesExistingHistoryAndSharedToolsWithIndependentMemoryConsent(memory: Bool) async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id, memory: memory)
        await model.runAutomationNow(id: automation.id)
        let run = try #require(model.automationHistory[automation.id]?.first)
        expectNoDifference(run.status, .ok)
        let request = try #require(await probe.shared.first)
        expectNoDifference(request.conversationID, id)
        #expect(request.tools.contains { $0.name == "SendMessage" })
        #expect(request.tools.contains { $0.name == "SendToAgent" })
        expectNoDifference(request.tools.contains { $0.name == "SearchMemory" }, memory)
        let context = request.messages.map(\.text).joined(separator: "\n")
        #expect(context.contains("DIRECT_PERSONA"))
        #expect(context.contains("REVIEWED_HISTORY"))
        #expect(context.contains("DIRECT_ROUTINE_TASK"))
        #expect(context.contains("host-bound background routine wake"))
        #expect(!context.contains("UNRELATED_PRIVATE_HISTORY"))
        expectNoDifference(context.contains("PRIVATE_SAVED_FACT"), memory)
        let plainCount = await probe.plain.count
        expectNoDifference(plainCount, 0)
        let durable = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        let published = try #require(durable.messages.first { $0.id == run.id })
        expectNoDifference(published.text, "SHARED_DIRECT_RESULT")
        #expect(!durable.messages.contains { $0.role == .user && $0.text == automation.prompt })
        #expect(!durable.messages.contains { $0.text.contains("PRIVATE_ASSISTANT_TEXT") })
        #expect(!model.running.contains(id))
        expectNoDifference(run.inputTokens, 8)
        expectNoDifference(run.outputTokens, 3)
    }
    @Test func unreviewedRoutineDoesNotReadAnyConversation() async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.runAutomationNow(id: automation.id)
        let sharedCount = await probe.shared.count
        expectNoDifference(sharedCount, 0)
        let request = try #require(await probe.plain.first)
        #expect(!request.messages.map(\.text).joined().contains("REVIEWED_HISTORY"))
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.map(\.text), ["REVIEWED_HISTORY"])
    }
    @Test(arguments: ["definition", "account", "persona", "binding", "busy", "question"])
    func staleOrBusyConsentDoesNotFallBack(change: String) async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        switch change {
        case "definition": await model.setAutomationEnabled(id: automation.id, enabled: false)
        case "account": model.settings.accountScope = "other"
        case "persona":
            var agent = try #require(model.agents.first { $0.id == automation.agentID })
            agent.instructions = "NEW_PERSONA"; #expect(await model.updateAgent(agent))
        case "binding":
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            model.conversations[index].agentBinding = .init(accountID: "other", agentID: automation.agentID)
        case "busy": model.running.insert(id)
        default:
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            let question = try AgentQuestion.parse(Data(#"{"prompt":"Choose","options":[{"label":"One"}]}"#.utf8))
            model.conversations[index].messages.append(.init(role: .assistant, text: "Pending question", transcriptCards: [
                .init(lifecycle: .waiting, payload: .widget(.init(title: "Choose", widgetKind: "choice",
                    question: .init(question: question, accountID: "local", memberIDs: []))))
            ]))
        }
        await model.runAutomationNow(id: automation.id)
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .error)
        let plainCount = await probe.plain.count, sharedCount = await probe.shared.count
        expectNoDifference(plainCount, 0)
        expectNoDifference(sharedCount, 0)
    }
    @Test func scheduledRoutineReopensReviewedConsentAndUsesActualRunIdentity() async throws {
        let (root, model, automation, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false), probe = RoutineDirectProbe()
        await reopened.registry.register(RoutineDirectProvider(probe: probe))
        await reopened.reloadWorkspaceData()
        reopened.conversations = try await ConversationStore(fileURL: root.appending(path: "conversations.json")).load()
        let due = try #require(reopened.automations.first { $0.id == automation.id }?.nextRunAt)
        await reopened.runAutomationScheduleTick(at: due)
        let run = try #require(reopened.automationHistory[automation.id]?.first)
        expectNoDifference(run.trigger, .schedule)
        expectNoDifference(run.status, .ok)
        #expect(reopened.conversations.first { $0.id == id }?.messages.contains { $0.id == run.id } == true)
        let sharedCount = await probe.shared.count
        expectNoDifference(sharedCount, 1)
    }
    private func seedNudgeActivity(root: URL, model: AppModel, id: UUID) async throws -> (ConversationStore, Date) {
        let activityAt = Date(timeIntervalSince1970: 1_800_000_000)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var chat = try #require(try await store.conversation(id: id))
        _ = try await store.updateReadState(conversationID: id, action: .read,
            at: activityAt.addingTimeInterval(-AutomationSpendGuard.idleInterval), expectedBinding: chat.agentBinding)
        chat.messages += (0..<AutomationSpendGuard.minimumUnreadCount).map { index in
            .init(role: .assistant, text: "UNREAD_FIXTURE_\(index)", createdAt: activityAt)
        }
        try await store.upsert(chat, replacingLoadedMessageIDs: [], historyComplete: true, activityAt: activityAt)
        model.conversations = try await store.load()
        return (store, activityAt.addingTimeInterval(1))
    }
    @Test func scheduledNudgePublishesTheHostCardBeforeOneEphemeralReminderWithoutChangingConsent() async throws {
        let (root, model, automation, id, probe) = try await fixture(activityProbe: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let bindings = model.automationDirectBindings
        let (store, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        await model.runAutomationScheduleTick(at: nudgeAt)
        let first = try #require(await probe.shared.first)
        let wake = try #require(first.messages.last)
        #expect(wake.text.contains("<system_reminder>"))
        #expect(wake.text.contains("Do NOT ask again"))
        let cardsAtInference = await probe.activityCardsAtInference
        expectNoDifference(cardsAtInference, [true])
        expectNoDifference(model.automationDirectBindings, bindings)
        #expect(!first.tools.contains { $0.name == "SearchMemory" })
        let next = try #require(model.automations.first { $0.id == automation.id }?.nextRunAt)
        await model.runAutomationScheduleTick(at: next)
        let requests = await probe.shared
        expectNoDifference(requests.count, 2)
        #expect(!requests[1].messages.map(\.text).joined().contains("<system_reminder>"))
        let durable = try #require(try await store.conversation(id: id))
        #expect(!durable.messages.contains { $0.text.contains("<system_reminder>") || $0.text == automation.prompt })
        expectNoDifference(durable.messages.filter { message in
            message.transcriptCards.contains { card in
                if case .widget(let widget) = card.payload { return widget.automationActivity != nil }
                return false
            }
        }.count, 1)
        expectNoDifference(model.automationHistory[automation.id]?.map(\.status), [.ok, .ok])
    }
    @Test func anAutomaticPauseKeepsTheOriginalNudgeCallbackBoundToItsReviewedDirectSession() async throws {
        let (root, model, automation, id, probe) = try await fixture(activityProbe: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let bindings = model.automationDirectBindings
        let (_, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        await model.runAutomationScheduleTick(at: nudgeAt)
        let nudge = try #require(model.conversationSpendGuardPresentation(id: id))
        #expect(!nudge.prompt.isPaused)
        let pauseAt = nudgeAt.addingTimeInterval(AutomationSpendGuard.pauseDelay)
        await model.runAutomationScheduleTick(at: pauseAt)
        let paused = try #require(model.conversationSpendGuardPresentation(id: id))
        #expect(paused.prompt.isPaused)
        #expect(nudge.bindingLease.isActive)
        expectNoDifference(nudge.prompt.id, paused.prompt.id)
        expectNoDifference(model.automationDirectBindings, bindings)
        let before = await probe.shared
        expectNoDifference(before.count, 1)
        await model.answerConversationSpendGuard(.keep, presentation: nudge, at: pauseAt.addingTimeInterval(1))
        #expect(model.errorMessage == nil)
        let resumed = try #require(model.automations.first { $0.id == automation.id })
        #expect(resumed.enabled && !resumed.guardPaused)
        expectNoDifference(model.automationDirectBindings, bindings)
        expectNoDifference(model.conversationSpendGuardPresentation(id: id) == nil, true)
        try await eventually { await probe.acknowledgments.count == 1 && !model.isConversationWorking(id) }
        let acknowledgment = try #require(await probe.acknowledgments.first)
        #expect(acknowledgment.messages.last?.text.contains(SpendGuardAnswer.keep.modelAcknowledgmentReminder) == true)
        await model.runAutomationScheduleTick(at: try #require(resumed.nextRunAt))
        let after = await probe.shared
        try #require(after.count == 2)
        #expect(!after[1].messages.map(\.text).joined().contains("<system_reminder>"))
    }

    @Test(arguments: [false, true])
    func canonicalActivityReminderDoesNotGrantAnUnreviewedTextOnlyRoutineHistoryOrTools(manual: Bool) async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, nudgeAt) = try await seedNudgeActivity(root: root, model: model, id: id)
        // The scheduler executor already exists. A later timezone preference
        // must apply at this admission, not retain its startup timezone.
        model.settings.timeZoneIdentifier = "Pacific/Honolulu"
        if manual { await model.runAutomationNow(id: automation.id) }
        else { await model.runAutomationScheduleTick(at: nudgeAt) }
        let request = try #require(await probe.plain.first), text = request.messages.map(\.text).joined()
        expectNoDifference(text.contains("<system_reminder>"), !manual)
        if !manual {
            // Exact local timestamps verify the current timezone preference
            // independently of system timezone abbreviation data (HST/HAST).
            #expect(text.contains("this chat since 2027-01-11 22:00 "))
            #expect(text.contains("by 2027-01-17 22:00 "))
        }
        #expect(!text.contains("REVIEWED_HISTORY"))
        #expect(!text.contains("UNREAD_FIXTURE_"))
        #expect(!text.contains("PRIVATE_SAVED_FACT"))
        expectNoDifference(request.tools, [])
        expectNoDifference(model.automationDirectBindings, [])
        let shared = await probe.shared
        expectNoDifference(shared.count, 0)
        let chat = try #require(try await store.conversation(id: id))
        let cards = chat.messages.flatMap(\.transcriptCards).filter { card in
            if case .widget(let widget) = card.payload { return widget.automationActivity != nil }
            return false
        }
        expectNoDifference(cards.count, manual ? 0 : 1)
        #expect(!chat.messages.contains { $0.text.contains("<system_reminder>") })
    }
    @Test(arguments: [SpendGuardAnswer.keep, .resume, .neverAsk])
    func pausedNativeCardRejectsNudgeOnlyChoicesBeforeReviewedConsentResumes(answer: SpendGuardAnswer) async throws {
        let (root, model, automation, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let binding = try #require(model.automationDirectBindings.first { $0.automationID == automation.id })
        // The first fixture scheduler is suspended and no run is active. Seed
        // a saved host pause, then reopen only the isolated test model/store.
        let routines = try AutomationService(storeURL: root.appending(path: "automations.json"))
        try await routines.answerSpendGuard(.pause, agentID: automation.agentID, at: base)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false), probe = RoutineDirectProbe()
        await reopened.registry.register(RoutineDirectProvider(probe: probe))
        await reopened.reloadWorkspaceData()
        reopened.conversations = try await ConversationStore(fileURL: root.appending(path: "conversations.json")).load()
        await reopened.reloadAutomationDetails()
        let prompt = try #require(reopened.automationSpendGuardPrompts.first { $0.agentID == automation.agentID })
        #expect(prompt.isPaused)
        if answer != .resume {
            // A paused native card shows only Resume / Stay paused. Keep and
            // Never ask belong to the nudge stage, not to this callback. Prove
            // rejection does not alter schedules, consent or the outbox bytes,
            // then exercise the actual displayed Resume option below.
            let definitions = reopened.automations
            let storeURL = root.appending(path: "automations.json")
            let bytes = try Data(contentsOf: storeURL)
            await reopened.answerAutomationSpendGuard(answer, prompt: prompt, at: base.addingTimeInterval(119))
            expectNoDifference(reopened.automations, definitions)
            expectNoDifference(reopened.automationDirectBindings, [binding])
            expectNoDifference(try Data(contentsOf: storeURL), bytes)
        }
        await reopened.answerAutomationSpendGuard(.resume, prompt: prompt, at: base.addingTimeInterval(120))
        expectNoDifference(reopened.automationDirectBindings, [binding])
        let resumed = try #require(reopened.automations.first { $0.id == automation.id })
        expectNoDifference(resumed.revision, automation.revision)
        await reopened.runAutomationScheduleTick(at: try #require(resumed.nextRunAt))
        let run = try #require(reopened.automationHistory[automation.id]?.first)
        expectNoDifference(run.status, .ok)
        expectNoDifference(run.trigger, .schedule)
        let plainCount = await probe.plain.count, sharedCount = await probe.shared.count
        expectNoDifference(plainCount, 0)
        expectNoDifference(sharedCount, 1)
        #expect(reopened.conversations.first { $0.id == id }?.messages.contains { $0.id == run.id } == true)
        let savedBindings = try AutomationDirectSessionBindingStore(url: root.appending(path: "automation-direct-sessions.json"))
        let durableBindings = await savedBindings.list()
        expectNoDifference(durableBindings, [binding])
    }
    @Test func questionSuspendsAndBlocksAnotherBackgroundRun() async throws {
        let (root, model, automation, id, probe) = try await fixture(question: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.runAutomationNow(id: automation.id)
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .ok)
        #expect(model.conversations.first { $0.id == id }?.messages.flatMap(\.transcriptCards).contains {
            if case .widget(let widget) = $0.payload { return widget.question?.isPending == true }; return false
        } == true)
        await model.runAutomationNow(id: automation.id)
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .error)
        let sharedCount = await probe.shared.count
        expectNoDifference(sharedCount, 1)
    }
    @Test func revokingConsentCancelsTheActiveRunWithoutPublishing() async throws {
        let gate = RoutineDirectGate()
        let (root, model, automation, id, probe) = try await fixture(gate: gate)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        let work = Task { await model.runAutomationNow(id: automation.id) }
        defer { work.cancel() }
        try await eventually { await gate.started }
        let grant = try #require(model.automationDirectBindings.first)
        await model.revokeRoutineDirectSession(grant)
        await gate.release()
        await work.value
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .cancelled)
        #expect(!model.conversations.first { $0.id == id }!.messages.contains { $0.text == "SHARED_DIRECT_RESULT" })
        #expect(!model.running.contains(id))
        let sharedCount = await probe.shared.count
        expectNoDifference(sharedCount, 1)
    }

    @Test(arguments: ["answer", "revoked", "account", "invalid"])
    func routineQuestionIsAnsweredOnlyByAnActualScopedHumanTurn(mode: String) async throws {
        let (root, model, automation, id, probe) = try await fixture(question: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.runAutomationNow(id: automation.id)
        let row = try #require(model.conversations.first { $0.id == id }?.messages.first { $0.transcriptCards.contains { $0.directQuestion != nil } })
        let card = try #require(row.transcriptCards.first { $0.directQuestion != nil })
        #expect(model.canAnswerDirectQuestion(conversationID: id, messageID: row.id, cardID: card.id))
        if mode == "revoked" { await model.revokeRoutineDirectSession(try #require(model.automationDirectBindings.first)) }
        if mode == "account" { model.settings.accountScope = "other" }
        await model.directQuestionAnswered(conversationID: id, messageID: row.id, cardID: card.id, answer: .option(mode == "invalid" ? 99 : 0))
        try await eventually { !model.running.contains(id) }
        let durable = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        let question = try #require(durable.messages.first { $0.id == row.id }?.transcriptCards.first { $0.id == card.id }?.directQuestion)
        let allowed = mode == "answer" || mode == "revoked"
        expectNoDifference(question.isPending, !allowed)
        let requests = await probe.shared
        expectNoDifference(requests.count, allowed ? 2 : 1)
        if allowed {
            let human = try #require(durable.messages.first { $0.id == question.responseMessageID })
            expectNoDifference(human.role, .user)
            expectNoDifference(human.text, "Inspect only")
            expectNoDifference(human.replyToMessageID, row.id)
            expectNoDifference(durable.messages.last?.text, "SHARED_DIRECT_RESULT")
            #expect(!requests.last!.messages.contains { $0.role == .system && $0.text.contains("host-bound background routine wake") })
        }
    }

    @Test(arguments: [false, true])
    func peerDispatchNeedsRealApprovalAndCannotBorrowBackgroundMemory(allow: Bool) async throws {
        let (root, model, automation, id, probe) = try await fixture(peer: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try #require(model.agents.first { $0.name == "Peer" })
        await model.registry.register(RoutineDirectProvider(probe: probe, peerID: peer.id))
        try await approve(model, automation: automation, id: id, memory: true)
        await model.setAutoReviewEnabled(true)
        let work = Task { await model.runAutomationNow(id: automation.id) }
        defer { work.cancel() }
        try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "SendToAgent" } }
        let approval = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "SendToAgent" })
        expectNoDifference(approval.action.target, .recipient(identifier: peer.id.uuidString))
        expectNoDifference(approval.action.context.conversationID, id)
        let runID = try currentRun(in: root, automationID: automation.id).id
        expectNoDifference(approval.fence.runID, runID)
        #expect(model.agentMessages.isEmpty)
        model.handleTranscriptCardIntent(allow ? .approveReview(reviewID: approval.id) : .rejectReview(reviewID: approval.id))
        await work.value
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .ok)
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.flatMap(\.toolActivities)
            .first { $0.name == "SendToAgent" }?.status, allow ? .succeeded : .failed)
        let requests = await probe.shared
        let peerRequests = requests.filter { $0.messages.first?.text.contains("PEER_PERSONA") == true }
        expectNoDifference(peerRequests.count, allow ? 1 : 0)
        for request in peerRequests {
            let context = request.messages.map(\.text).joined(separator: "\n")
            #expect(!request.tools.contains { $0.name == "SearchMemory" })
            #expect(!context.contains("PRIVATE_SAVED_FACT"))
            #expect(!context.contains("PRIVATE_PEER_FACT"))
            #expect(!context.contains("REVIEWED_HISTORY"))
            #expect(context.contains("Review only the explicitly delivered fixture task."))
        }
        expectNoDifference(model.agentMessages.contains { $0.recipientID == peer.id }, allow)
        #expect(!model.running.contains(id))
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test func reviewedSessionCannotDowngradeToPlainAssistantOutput() async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.registry.register(RoutineDirectProvider(supportsTools: false, probe: probe))
        await model.runAutomationNow(id: automation.id)
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .error)
        let plain = await probe.plain, shared = await probe.shared
        #expect(plain.isEmpty)
        #expect(shared.isEmpty)
        #expect(!model.conversations.first { $0.id == id }!.messages.contains { $0.text == "LEGACY_DIRECT" })
        #expect(!model.running.contains(id))
    }

    @Test(arguments: ["definition", "account", "persona", "model", "projectedModel", "deleted"])
    func changingTheReviewedSessionWhileTheSheetIsOpenCannotArmIt(change: String) async throws {
        let (root, model, automation, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let edit = try #require(model.beginRoutineDirectSessionEdit(automation))
        var restoreProjection: Task<Void, Never>?
        switch change {
        case "definition": await model.setAutomationEnabled(id: automation.id, enabled: false)
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        case "persona":
            var profile = try #require(model.agents.first { $0.id == automation.agentID })
            profile.instructions = "Changed after review"; #expect(await model.updateAgent(profile))
        case "model", "projectedModel":
            var conversation = try #require(model.conversations.first { $0.id == id })
            conversation.reasoningEffort = .high
            if change == "model" {
                try await ConversationStore(fileURL: root.appending(path: "conversations.json")).upsert(
                    conversation, replacingLoadedMessageIDs: [], historyComplete: true)
            } else {
                let index = try #require(model.conversations.firstIndex { $0.id == id })
                let originalProjection = model.conversations
                model.conversations[index] = conversation
                // A queued canonical snapshot can restore the old projection
                // at the first admission await. It must not hide this mismatch.
                restoreProjection = Task { @MainActor in model.conversations = originalProjection }
            }
        default: model.deleteConversation(id: id)
        }
        #expect(await model.saveRoutineDirectSession(edit, conversationID: id, memoryAccess: .savedFacts) == false)
        await restoreProjection?.value
        #expect(model.automationDirectBindings.isEmpty)
        let saved = try AutomationDirectSessionBindingStore(url: root.appending(path: "automation-direct-sessions.json"))
        let bindings = await saved.list()
        #expect(bindings.isEmpty)
    }

    @Test func groupAndSoloConsentCannotSilentlyReplaceEachOther() async throws {
        let (root, model, automation, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await model.createGroup(name: "Fixture group", summary: "Explicit audience", memberIDs: [automation.agentID]))
        let group = try #require(model.groups.first)
        let groupEdit = try #require(model.beginRoutineGroupSessionEdit(automation))
        try await approve(model, automation: automation, id: id)
        #expect(await model.saveRoutineGroupSession(groupEdit, groupID: group.id, memoryAccess: .savedFacts) == false)
        #expect(model.automationGroupBindings.isEmpty)
        await model.revokeRoutineDirectSession(try #require(model.automationDirectBindings.first))
        #expect(await model.saveRoutineGroupSession(groupEdit, groupID: group.id, memoryAccess: .none))
        let directEdit = try #require(model.beginRoutineDirectSessionEdit(automation))
        #expect(await model.saveRoutineDirectSession(directEdit, conversationID: id, memoryAccess: .savedFacts) == false)
        #expect(model.automationDirectBindings.isEmpty)
        expectNoDifference(model.automationGroupBindings.first?.groupID, group.id)
    }

    @Test func backgroundHistoryDoesNotImplicitlyReadOrForwardOldAttachments() async throws {
        let (root, model, automation, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var conversation = try #require(model.conversations.first { $0.id == id })
        let image = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "private-not-imported.png",
            mimeType: "image/png", byteCount: 100, kind: .image, createdAt: Date(timeIntervalSince1970: 1_000))
        conversation.messages[0].attachments = [image]
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).upsert(
            conversation, replacingLoadedMessageIDs: [], historyComplete: true)
        let index = try #require(model.conversations.firstIndex { $0.id == id })
        model.conversations[index] = conversation
        try await approve(model, automation: automation, id: id)
        await model.runAutomationNow(id: automation.id)
        expectNoDifference(model.automationHistory[automation.id]?.first?.status, .ok)
        let request = try #require(await probe.shared.first)
        #expect(request.attachmentsByMessageID.isEmpty)
        #expect(request.messages.allSatisfy { $0.attachments.isEmpty && $0.remoteAttachment == nil && $0.remoteImages == nil })
        #expect(!request.messages.map(\.text).joined().contains(image.filename))
        let saved = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        expectNoDifference(saved.messages.first?.attachments, [image])
    }

    @Test func silenceLeavesOnlyActualRunEvidenceAndNoPrivateText() async throws {
        let (root, model, automation, id, _) = try await fixture(silent: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.runAutomationNow(id: automation.id)
        let run = try #require(model.automationHistory[automation.id]?.first)
        expectNoDifference(run.status, .ok)
        let row = try #require(model.conversations.first { $0.id == id }?.messages.first { $0.id == run.id })
        expectNoDifference(row.text, "")
        expectNoDifference(row.deliveryStatus, .succeeded)
        #expect(row.transcriptCards.contains { $0.id == run.id && $0.lifecycle == .succeeded })
        #expect(!model.running.contains(id))
    }

    @Test(arguments: [false, true]) func writeRetainsBothRealApprovalBoundaries(allow: Bool) async throws {
        let (root, model, automation, id, _) = try await fixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.setAutoReviewEnabled(true)
        let work = Task { await model.runAutomationNow(id: automation.id) }
        defer { work.cancel() }
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        let review = try #require(model.pendingAutoReviewApprovals.first)
        expectNoDifference(review.action.context.conversationID, id)
        let actual = try currentRun(in: root, automationID: automation.id)
        expectNoDifference(review.fence.runID, actual.id)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "routine-created.txt").path))
        model.handleTranscriptCardIntent(.approveReview(reviewID: review.id))
        try await eventually { !model.pendingToolApprovals.isEmpty }
        let local = try #require(model.pendingToolApprovals.first)
        expectNoDifference(local.conversationID, id)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "routine-created.txt").path))
        model.resolveLocalToolApproval(id: local.id, allowed: allow)
        await work.value
        expectNoDifference(FileManager.default.fileExists(atPath: root.appending(path: "routine-created.txt").path), allow)
        if allow { expectNoDifference(try String(contentsOf: root.appending(path: "routine-created.txt"), encoding: .utf8), "APPROVED_DIRECT_WRITE") }
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.flatMap(\.toolActivities).first { $0.name == "local__write_file" }?.status, allow ? .succeeded : .failed)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty)
    }

    @Test(arguments: ["revoke", "account", "definition", "delete", "persona"])
    func staleLocalApprovalCannotWriteAfterRevocation(change: String) async throws {
        let (root, model, automation, id, _) = try await fixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, automation: automation, id: id)
        await model.setAutoReviewEnabled(true)
        let work = Task { await model.runAutomationNow(id: automation.id) }
        defer { work.cancel() }
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        model.handleTranscriptCardIntent(.approveReview(reviewID: try #require(model.pendingAutoReviewApprovals.first).id))
        try await eventually { !model.pendingToolApprovals.isEmpty }
        let pending = try #require(model.pendingToolApprovals.first)
        switch change {
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        case "definition": await model.setAutomationEnabled(id: automation.id, enabled: false)
        case "delete": model.deleteConversation(id: id)
        case "persona":
            var profile = try #require(model.agents.first { $0.id == automation.agentID })
            profile.instructions = "New persona"; #expect(await model.updateAgent(profile))
        default: await model.revokeRoutineDirectSession(try #require(model.automationDirectBindings.first))
        }
        model.resolveLocalToolApproval(id: pending.id, allowed: true)
        await work.value
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "routine-created.txt").path))
        #expect(!model.running.contains(id))
        #expect(model.pendingToolApprovals.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        let service = try AutomationService(storeURL: root.appending(path: "automations.json"))
        let actual = await service.history(automationID: automation.id).first
        expectNoDifference(actual?.status, .cancelled)
    }
}
