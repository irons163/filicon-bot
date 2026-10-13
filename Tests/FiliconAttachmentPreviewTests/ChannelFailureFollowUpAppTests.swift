import Foundation
import Combine
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconAutoReview
import FiliconChannels
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor ChannelFailureProbe {
    var requests: [InferenceRequest] = []
    var sends: [ChannelOutbound] = []
    var results: [NormalizedToolResult] = []
    var attemptedTools = 0
    var toolFailures = 0
    var protocolRejections: [ToolLoopError] = []
    var settingsResults: [Bool] = []
    func request(_ value: InferenceRequest) { requests.append(value) }
    func send(_ value: ChannelOutbound) { sends.append(value) }
    func result(_ value: NormalizedToolResult) { results.append(value) }
    func attempted() { attemptedTools += 1 }
    func failed() { toolFailures += 1 }
    func rejected(_ error: ToolLoopError) { protocolRejections.append(error) }
    func settingsResult(_ succeeded: Bool) { settingsResults.append(succeeded) }
}

private actor ChannelFailureGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var isWaiting: Bool { !waiters.isEmpty }
    func wait() async {
        if !opened { await withCheckedContinuation { waiters.append($0) } }
    }
    func open() {
        opened = true
        let values = waiters; waiters.removeAll()
        for value in values { value.resume() }
    }
}

private struct FailedChannelConnector: ChannelConnector {
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Offline failure fixture")
    let probe: ChannelFailureProbe
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress,
              connection: ChannelConnection, idempotencyKey: UUID) async throws {
        await probe.send(message)
        throw ChannelServiceError.authExpired("PRIVATE_CONNECTOR_TOKEN never belongs in a model request")
    }
}

private struct ChannelFailureProvider: InteractiveToolProvider {
    enum Behavior { case correction, privateText, silence, fail, externalAttempt }
    var supportsTools = true
    var descriptor: ProviderDescriptor {
        .init(id: "channel-failure-fixture", displayName: "Offline failure follow-up",
            requiresAPIKey: false, supportsToolCalling: supportsTools)
    }
    let probe: ChannelFailureProbe
    var behavior: Behavior = .correction
    var gate: ChannelFailureGate?
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.transport("Wrong runner")) }
    }
    func stream(_ request: InferenceRequest,
                executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    await probe.request(request)
                    // Deliberately allow a late callback after cancellation:
                    // the host, not a cooperative provider, must fence it.
                    await gate?.wait()
                    if behavior == .fail { throw ProviderError.transport("Offline failure follow-up fixture") }
                    if behavior == .externalAttempt {
                        await probe.attempted()
                        let result = try await executeTool(.init(id: "forbidden-retry", name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["type": "text", "content": "FORBIDDEN_EXTERNAL_RETRY", "channel": "slack:C_ORIGINAL"])))
                        await probe.result(result)
                    }
                    if behavior == .correction || behavior == .externalAttempt {
                        await probe.attempted()
                        let result = try await executeTool(.init(id: "failure-correction", name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["type": "text", "content": "That Slack message was not delivered. Reconnect before any newly approved send."])))
                        await probe.result(result)
                    }
                    if behavior != .silence { continuation.yield(.textDelta("PRIVATE_FAILURE_DRAFT")) }
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch {
                    if let protocolError = error as? ToolLoopError { await probe.rejected(protocolError) }
                    await probe.failed(); continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct ChannelFailureSettingsProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "channel-failure-fixture", displayName: "Offline failure settings", requiresAPIKey: false)
    let probe: ChannelFailureProbe
    let enabled: Bool
    let gate: ChannelFailureGate?
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.request(request)
                let failure = request.messages.contains { $0.role == .system && $0.text == ChannelFailureFollowUpNotice.instructions }
                // This provider deliberately invokes the executor after Stop;
                // cancellation of the host's original grant must reject it.
                await gate?.wait()
                do {
                    #expect(failure || request.messages.last?.text == "FRESH_HUMAN_NOTIFICATION_REQUEST")
                    #expect(request.tools.contains { $0.name == "update_state" })
                    let result = try await executeTool(.init(id: "failure-settings", name: "update_state",
                        argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                    await probe.settingsResult(!result.isError)
                    if failure { continuation.yield(.textDelta("PRIVATE_FAILURE_SETTINGS_DRAFT")) }
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch {
                    await probe.settingsResult(false); continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Original direct member channel failure follow-up", .timeLimit(.minutes(1)))
@MainActor struct ChannelFailureFollowUpAppTests {
    private let date = Date(timeIntervalSince1970: 1_900_000_000)
    private let conversationID = UUID(uuidString: "38000000-0000-0000-0000-000000000001")!

    private struct Fixture {
        let root: URL
        let model: AppModel
        let store: ConversationStore
        let owner: AgentProfile
        let other: Conversation
        let channels: ChannelService
        let connector: FailedChannelConnector
        let probe: ChannelFailureProbe
        let proposal: ChannelPublication
        let queued: ChannelDelivery
    }

    private func fixture(terminalBeforeBootstrap: Bool = true, route: ChannelDeliveryOrigin.Route = .directConversation,
                         behavior: ChannelFailureProvider.Behavior = .correction, gate: ChannelFailureGate? = nil,
                         memoryMode: String? = nil, root: URL? = nil, addressedHistory: Bool = false,
                         quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> Fixture {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "filicon-channel-failure-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try await agents.create(name: "Original owner", instructions: "FAILURE_ORIGINAL_PERSONA",
            providerID: "channel-failure-fixture", modelID: "fixture", at: date)
        if let memoryMode {
            let suggestions = try await agents.memorySuggestions(accountID: "local", agentID: owner.id)
            try await agents.setMemorySuggestionsEnabled(true, expected: suggestions.settings, lifetime: .init())
            if memoryMode == "episodes" {
                let episodes = try await agents.memoryEpisodeSettings(accountID: "local", agentID: owner.id)
                try await agents.setMemoryEpisodesEnabled(true, expected: episodes, lifetime: .init())
            } else {
                let synthesis = try await agents.memorySynthesisSettings(accountID: "local", agentID: owner.id)
                try await agents.setMemorySynthesisEnabled(true, expected: synthesis, lifetime: .init())
            }
        }
        var original = Conversation(id: conversationID, title: "Original", providerID: owner.providerID,
            modelID: owner.modelID, messages: [.init(role: .user, text: "ORIGINAL_REVIEWED_HISTORY", createdAt: date)], updatedAt: date)
        original.agentBinding = .init(accountID: "local", agentID: owner.id)
        if addressedHistory { DirectMessageAddressing.assignMissing(in: &original) }
        let other = Conversation(id: UUID(uuidString: "38000000-0000-0000-0000-000000000002")!, title: "Unrelated",
            messages: [.init(id: UUID(uuidString: "38000000-0000-0000-0000-000000000003")!,
                             role: .user, text: "OTHER_CHAT_PRIVATE_HISTORY", createdAt: date)], updatedAt: date)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([original, other])
        let probe = ChannelFailureProbe(), channels = try ChannelService(storeURL: root.appending(path: "channels.json"),
            newDeliveryID: { UUID(uuidString: "38000000-0000-0000-0000-000000000004")! })
        let connector = FailedChannelConnector(probe: probe)
        await channels.register(connector)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Own connection",
            secretReference: "keychain://channels/TEST-only-never-read", agentID: owner.id, ownerAccountID: "local")
        try await channels.saveConnection(connection)
        let proposal = try await channels.proposePublication(agentID: owner.id, accountID: "local",
            outbound: .init(text: "Original reviewed outbound"), to: .init(platform: "slack", channelID: "C_ORIGINAL"))
        let queued = try await channels.enqueueApprovedPublication(proposal, lifetime: .init(),
            idempotencyKey: UUID(uuidString: "38000000-0000-0000-0000-000000000005")!, at: date,
            origin: .init(route: route, conversationID: conversationID,
                senderID: route == .directConversation ? conversationID : owner.id,
                senderName: owner.name, runID: UUID(uuidString: "38000000-0000-0000-0000-000000000006")!,
                callID: "reviewed-original-send", intent: .init(kind: .text, text: proposal.outbound.text)))
        if terminalBeforeBootstrap { await channels.flush(now: date) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            quotaFaultInjector: quotaFaultInjector, channelService: channels, channelConnectors: [connector])
        await model.registry.register(ChannelFailureProvider(probe: probe, behavior: behavior, gate: gate))
        await model.bootstrap()
        return .init(root: root, model: model, store: store, owner: owner, other: other,
            channels: channels, connector: connector, probe: probe, proposal: proposal, queued: queued)
    }

    private func deliverFailure(_ f: Fixture) async {
        await f.channels.flush(now: date)
        await f.model.reconcileChannelPublications()
        await f.model.reconcileChannelFailureFollowUps()
    }

    private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while try await !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await condition(), "The isolated runner must settle rather than leave a spinner")
    }

    private func waitForCompletion(_ f: Fixture) async throws {
        try await waitUntil {
            let records = await f.channels.failureFollowUps()
            return records.count == 1 && records[0].status != .running && !f.model.isConversationWorking(conversationID)
        }
    }

    @Test func terminalFailureWakesOriginalBoundDirectRunnerWithoutResending() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await waitForCompletion(f)
        let requests = await f.probe.requests
        #expect(requests.count == 1, "A terminal failure must reach the original bound member's shared runner")
        guard let request = requests.first else { return }
        expectNoDifference(request.conversationID, conversationID)
        #expect(request.messages.first?.text.contains("FAILURE_ORIGINAL_PERSONA") == true)
        #expect(request.messages.contains { $0.text.contains("ORIGINAL_REVIEWED_HISTORY") })
        #expect(!request.messages.contains { $0.text.contains("OTHER_CHAT_PRIVATE_HISTORY") || $0.text.contains("PRIVATE_CONNECTOR_TOKEN") })
        #expect(request.messages.contains { $0.role == .system && $0.text == ChannelFailureFollowUpNotice.instructions })
        #expect(request.messages.last?.text.contains("was not delivered") == true)
        let saved = try #require(try await f.store.conversation(id: conversationID))
        #expect(saved.messages.contains { $0.role == .assistant && $0.text.hasPrefix("That Slack message was not delivered.") })
        #expect(!saved.messages.contains { $0.text == "PRIVATE_FAILURE_DRAFT" })
        #expect(!saved.messages.contains { $0.role == .user && $0.text.contains("Host failure facts") })
        let terminal = try #require(await f.channels.delivery(id: f.queued.id))
        expectNoDifference(terminal.status, .deadLetter)
        let sends = await f.probe.sends, deliveries = await f.channels.deliveries(), records = await f.channels.failureFollowUps()
        expectNoDifference(sends, [f.proposal.outbound]); expectNoDifference(deliveries, [terminal])
        expectNoDifference(records.first?.status, .completed)
        let unrelated = try #require(try await f.store.conversation(id: f.other.id)); expectNoDifference(unrelated, f.other)
    }

    @Test(arguments: ["busy", "unselected", "off-page"])
    func originalOwnerIsDeferredOrRestoredWithoutRetargeting(mode: String) async throws {
        let f = try await fixture(terminalBeforeBootstrap: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.model.selection = f.other.id
        if mode == "busy" { f.model.running.insert(conversationID) }
        if mode == "off-page" { f.model.conversations.removeAll { $0.id == conversationID } }
        await deliverFailure(f)
        if mode == "busy" {
            let unclaimed = await f.channels.failureFollowUps(), requests = await f.probe.requests
            expectNoDifference(unclaimed, []); expectNoDifference(requests.count, 0)
            f.model.running.remove(conversationID)
            await f.model.reconcileChannelFailureFollowUps()
        }
        try await waitForCompletion(f)
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 1); expectNoDifference(requests.first?.conversationID, conversationID)
        expectNoDifference(f.model.selection, f.other.id)
        let other = try #require(try await f.store.conversation(id: f.other.id)); expectNoDifference(other, f.other)
        for _ in 0..<3 { await f.model.reconcileChannelFailureFollowUps() }
        let restored = try ChannelService(storeURL: f.root.appending(path: "channels.json"), now: { Date(timeIntervalSince1970: 1_900_000_100) })
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false,
            channelService: restored, channelConnectors: [f.connector])
        await reopened.registry.register(ChannelFailureProvider(probe: f.probe))
        await reopened.bootstrap(); await reopened.reconcileChannelFailureFollowUps()
        let finalRequests = await f.probe.requests, sends = await f.probe.sends
        expectNoDifference(finalRequests.count, requests.count); expectNoDifference(sends, [f.proposal.outbound])
    }

    @Test(arguments: ["foreign-account", "hidden", "unbound", "ambiguous", "archived", "no-tools", "group", "deleted"])
    func unavailableOriginalRecipientNeverFallsBackToSelectedChat(mode: String) async throws {
        let f = try await fixture(terminalBeforeBootstrap: false, route: mode == "group" ? .groupConversation : .directConversation)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.model.selection = f.other.id
        let index = try #require(f.model.conversations.firstIndex { $0.id == conversationID })
        switch mode {
        case "foreign-account": f.model.settings.accountScope = "foreign-fixture"
        case "hidden": f.model.conversations[index].hiddenAt = date
        case "unbound": f.model.conversations[index].agentBinding = nil
        case "ambiguous":
            var duplicate = Conversation(title: "Ambiguous", updatedAt: date)
            duplicate.agentBinding = .init(accountID: "local", agentID: f.owner.id)
            try await f.store.upsert(duplicate, replacingLoadedMessageIDs: [], historyComplete: true)
            f.model.conversations.append(duplicate)
        case "archived": await f.model.archiveAgent(id: f.owner.id)
        case "no-tools": await f.model.registry.register(ChannelFailureProvider(supportsTools: false, probe: f.probe))
        case "deleted": f.model.deleteConversation(id: conversationID)
        default: break
        }
        await deliverFailure(f)
        for _ in 0..<3 { await f.model.reconcileChannelFailureFollowUps() }
        let records = await f.channels.failureFollowUps(), requests = await f.probe.requests, sends = await f.probe.sends
        expectNoDifference(records, []); expectNoDifference(requests.count, 0); expectNoDifference(sends, [f.proposal.outbound])
        #expect(!f.model.isConversationWorking(conversationID))
        let other = try #require(try await f.store.conversation(id: f.other.id)); expectNoDifference(other, f.other)
    }

    @Test(arguments: ["stop", "account-ABA", "binding-ABA", "provider-ABA", "model-ABA", "reasoning-ABA", "hidden-ABA", "sidebar-hide-ABA", "persona-ABA", "saved-persona-ABA", "archive-restore", "duplicate-ABA", "durable-rebind", "acknowledge"])
    func revokedWakeRejectsLateProviderPublicationAndCannotReplay(mode: String) async throws {
        let gate = ChannelFailureGate()
        defer { Task { await gate.open() } }
        let f = try await fixture(terminalBeforeBootstrap: false, gate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        f.model.selection = conversationID
        await deliverFailure(f)
        try await waitUntil { await gate.isWaiting }
        let index = try #require(f.model.conversations.firstIndex { $0.id == conversationID })
        let original = f.model.conversations[index]
        switch mode {
        case "stop": f.model.cancel()
        case "account-ABA":
            await f.model.cancelAutoReviewApprovals(nextAccountID: "foreign-fixture")
            f.model.settings.accountScope = "foreign-fixture"
            await f.model.cancelAutoReviewApprovals(nextAccountID: "local"); f.model.settings.accountScope = "local"
        case "binding-ABA":
            f.model.conversations[index].agentBinding = nil; f.model.conversations[index].agentBinding = original.agentBinding
        case "provider-ABA": f.model.conversations[index].providerID = "away"; f.model.conversations[index].providerID = original.providerID
        case "model-ABA": f.model.conversations[index].modelID = "away"; f.model.conversations[index].modelID = original.modelID
        case "reasoning-ABA": f.model.conversations[index].reasoningEffort = .high; f.model.conversations[index].reasoningEffort = original.reasoningEffort
        case "hidden-ABA": f.model.conversations[index].hiddenAt = date; f.model.conversations[index].hiddenAt = nil
        case "sidebar-hide-ABA":
            #expect(await f.model.saveBoundConversationVisibility(id: conversationID, hidden: true))
            #expect(await f.model.saveBoundConversationVisibility(id: conversationID, hidden: false))
        case "persona-ABA":
            let ai = try #require(f.model.agents.firstIndex { $0.id == f.owner.id })
            let instructions = f.model.agents[ai].instructions
            f.model.agents[ai].instructions = "Changed persona"; f.model.agents[ai].instructions = instructions
        case "saved-persona-ABA":
            var profile = f.owner; profile.instructions = "Changed saved persona"
            #expect(await f.model.updateAgent(profile)); #expect(await f.model.updateAgent(f.owner))
        case "archive-restore": await f.model.archiveAgent(id: f.owner.id); await f.model.restoreAgent(id: f.owner.id)
        case "duplicate-ABA":
            var duplicate = Conversation(title: "Ambiguous", updatedAt: date); duplicate.agentBinding = original.agentBinding
            f.model.conversations.append(duplicate); f.model.conversations.removeAll { $0.id == duplicate.id }
        case "durable-rebind":
            var rebound = try #require(try await f.store.conversation(id: conversationID))
            rebound.agentBinding = .init(accountID: "local", agentID: UUID(uuidString: "38000000-0000-0000-0000-000000000099")!)
            try await f.store.upsert(rebound, replacingLoadedMessageIDs: Set(rebound.messages.map(\.id)), historyComplete: true)
        case "acknowledge":
            let wake = try #require(await f.channels.failureWakes().first)
            await f.model.acknowledgeChannelFailure(id: wake.id)
        default: break
        }
        await gate.open()
        try await waitForCompletion(f)
        try await waitUntil { await f.probe.attemptedTools == 1 }
        let requests = await f.probe.requests, results = await f.probe.results, records = await f.channels.failureFollowUps()
        expectNoDifference(requests.count, 1); expectNoDifference(records.first?.status, .cancelled)
        #expect(results.allSatisfy { $0.isError })
        let canonical = try #require(try await f.store.conversation(id: conversationID))
        #expect(!canonical.messages.contains { $0.text.hasPrefix("That Slack message was not delivered.") || $0.text == "PRIVATE_FAILURE_DRAFT" })
        for _ in 0..<3 { await f.model.reconcileChannelFailureFollowUps() }
        let finalRequests = await f.probe.requests, sends = await f.probe.sends
        expectNoDifference(finalRequests.count, requests.count); expectNoDifference(sends, [f.proposal.outbound])
        let other = try #require(try await f.store.conversation(id: f.other.id)); expectNoDifference(other, f.other)
    }

    @Test(arguments: [ChannelFailureProvider.Behavior.privateText, .silence, .fail, .externalAttempt])
    fileprivate func privateOrFailedDraftSettlesAndNeverGrantsExternalRetry(behavior: ChannelFailureProvider.Behavior) async throws {
        let f = try await fixture(behavior: behavior); defer { try? FileManager.default.removeItem(at: f.root) }
        try await waitForCompletion(f)
        let records = await f.channels.failureFollowUps(), requests = await f.probe.requests, results = await f.probe.results
        expectNoDifference(records.first?.status, behavior == .fail || behavior == .externalAttempt ? .failed : .completed)
        expectNoDifference(requests.count, 1)
        let tool = try #require(requests.first?.tools.first { $0.name == "SendMessage" })
        let schema = try #require(JSONSerialization.jsonObject(with: tool.inputSchema) as? [String: Any])
        #expect((schema["properties"] as? [String: Any])?["channel"] == nil)
        let canonical = try #require(try await f.store.conversation(id: conversationID))
        #expect(!canonical.messages.contains { $0.text == "PRIVATE_FAILURE_DRAFT" || $0.text == "FORBIDDEN_EXTERNAL_RETRY" })
        if behavior == .externalAttempt {
            // The schema rejects this unsupported destination before any host
            // executor runs. A protocol error ends the interactive turn; it is
            // not an executor's normal error result or a successful correction.
            let rejections = await f.probe.protocolRejections, attempts = await f.probe.attemptedTools
            expectNoDifference(rejections, [.schemaMismatch(callID: "forbidden-retry", detail: "unknown property 'channel'")])
            expectNoDifference(attempts, 1); expectNoDifference(results, [])
            #expect(!canonical.messages.contains { $0.text.hasPrefix("That Slack message was not delivered.") })
        }
        let agentState = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.root.appending(path: "agents.json"))) as? [String: Any])
        #expect(try #require(agentState["memoryEpisodes"] as? [Any]).isEmpty)
        #expect(try #require(agentState["memorySuggestions"] as? [Any]).isEmpty)
        #expect(f.model.pendingAutoReviewApprovals.isEmpty && f.model.pendingToolApprovals.isEmpty)
        await f.channels.flush(now: date.addingTimeInterval(1_000))
        for _ in 0..<3 { await f.model.reconcileChannelFailureFollowUps() }
        let sends = await f.probe.sends, finalRequests = await f.probe.requests
        expectNoDifference(sends, [f.proposal.outbound]); expectNoDifference(finalRequests.count, requests.count)
    }

    @Test(arguments: ["episodes", "synthesis"])
    func failureNoticeDoesNotCollectMemoryEvenWhenHumanEnabledIt(mode: String) async throws {
        let f = try await fixture(memoryMode: mode); defer { try? FileManager.default.removeItem(at: f.root) }
        try await waitForCompletion(f)
        let state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.root.appending(path: "agents.json"))) as? [String: Any])
        for key in ["memoryEpisodes", "memorySuggestions", "memorySuggestionReceipts", "memoryTemporalReviews", "memories"] {
            #expect(try #require(state[key] as? [Any]).isEmpty, "A host failure wake must not become human memory evidence: \(key)")
        }
        let suggestions = try #require(state["memorySuggestionSettings"] as? [[String: Any]])
        #expect(suggestions.first?["enabled"] as? Bool == true)
        let memorySettings = try #require(state[mode == "episodes" ? "memoryEpisodeSettings" : "memorySynthesisSettings"] as? [[String: Any]])
        #expect(memorySettings.first?["enabled"] as? Bool == true)
        let requests = await f.probe.requests, sends = await f.probe.sends
        expectNoDifference(requests.count, 1); expectNoDifference(sends, [f.proposal.outbound])
        let canonical = try #require(try await f.store.conversation(id: conversationID))
        expectNoDifference(canonical.messages.filter { $0.role == .user }.map(\.text), ["ORIGINAL_REVIEWED_HISTORY"])
        #expect(canonical.messages.contains { $0.text.hasPrefix("That Slack message was not delivered.") })
    }

    @Test(arguments: ["stop", "binding-ABA", "acknowledge", "rename"].flatMap { mutation in
        ["before-tool", "approval", "quota"].flatMap { stage in [false, true].map { (mutation, stage, $0) } }
    })
    func failureNotificationSettingsKeepOriginalWake(scenario: (mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseFailureNotificationSettings(scenario: scenario)
    }

    @Test(arguments: [false, true])
    func acceptedFailureSettingsReviewSurvivesBlockedCardSave(enabled: Bool) async throws {
        try await exerciseFailureNotificationSettings(scenario: ("stop", "quota", enabled), lockApprovedCardSave: true)
    }

    private func settingsReview(_ f: Fixture, after id: String? = nil) async throws -> PendingApproval {
        try await waitUntil { f.model.pendingAutoReviewApprovals.contains { $0.id != id } }
        let pending = try #require(f.model.pendingAutoReviewApprovals.first { $0.id != id })
        expectNoDifference(pending.action.context.conversationID, conversationID)
        expectNoDifference(pending.action.context.metadata["tool"], "update_state")
        expectNoDifference(pending.action.context.metadata["agentStateTarget"], "settings")
        expectNoDifference(pending.action.context.metadata["agentSidebarConversationID"], nil)
        try await waitUntil {
            guard let canonical = try await f.store.conversation(id: conversationID) else { return false }
            return canonical.messages.contains { $0.id == pending.fence.runID && $0.toolActivities.contains {
                $0.id.rawValue == pending.action.context.toolCallID && $0.status == .running
            } } && canonical.messages.flatMap(\.transcriptCards).contains {
                if case .autoReview(let value) = $0.payload { return value.reviewID == pending.id && $0.lifecycle == .waiting }
                return false
            }
        }
        return pending
    }

    private func exerciseFailureNotificationSettings(scenario: (mutation: String, stage: String, enabled: Bool),
        lockApprovedCardSave: Bool = false) async throws {
        let (mutation, stage, enabled) = scenario
        let revoked = mutation != "rename"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-failure-settings-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root), gate = ChannelFailureGate()
        defer { barrier.open(); Task { await gate.open() }; try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(terminalBeforeBootstrap: false, root: root, addressedHistory: true,
            quotaFaultInjector: { try barrier.inject($0) })
        var initial = try #require(f.model.agents.first { $0.id == f.owner.id })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await f.model.updateAgent(initial))
        await f.model.setAutoReviewEnabled(true)
        await f.model.setAutoReviewRules(allow: ["update_state"], ask: [])
        await f.model.registry.register(ChannelFailureSettingsProvider(probe: f.probe, enabled: enabled,
            gate: stage == "before-tool" ? gate : nil))
        let original = try #require(try await f.store.conversation(id: conversationID))
        let humanRows = original.messages.filter { $0.role == .user }
        f.model.selection = conversationID; f.model.route = .conversation(conversationID)

        let hold = lockApprovedCardSave ? try SidebarApprovalWriteHold(databaseURL: root.appending(path: "conversations.sqlite3")) : nil
        defer { hold?.close() }
        var protectedReviewID: String?
        let subscription = hold.map { hold in
            f.model.$conversations.sink { chats in
                guard let protectedReviewID, chats.flatMap(\.messages).flatMap(\.transcriptCards).contains(where: {
                    guard $0.lifecycle == .approved, case .autoReview(let value) = $0.payload else { return false }
                    return value.reviewID == protectedReviewID
                }) else { return }
                do { try hold.hold() } catch { Issue.record(error) }
            }
        }
        defer { subscription?.cancel() }

        await deliverFailure(f)
        var approval: PendingApproval?
        if stage == "before-tool" {
            try await waitUntil { await gate.isWaiting }
            #expect(f.model.pendingAutoReviewApprovals.isEmpty)
        } else { approval = try await settingsReview(f) }
        let wake = try #require(await f.channels.failureWakes().first)
        let admitted = try #require(await f.channels.failureFollowUps().first)
        expectNoDifference(admitted.id, wake.id)
        expectNoDifference(admitted.deliveryID, f.queued.id)
        expectNoDifference(admitted.connectionID, f.queued.connectionID)
        expectNoDifference(admitted.accountID, "local")
        expectNoDifference(admitted.agentID, f.owner.id)
        expectNoDifference(admitted.conversationID, conversationID)
        expectNoDifference(admitted.status, .running)
        if let approval { expectNoDifference(approval.fence.runID, wake.id) }
        let terminal = try #require(await f.channels.delivery(id: f.queued.id))
        expectNoDifference(terminal.status, .deadLetter)
        let before = try #require(try await f.store.conversation(id: conversationID))
        let published = try #require(before.messages.first { $0.externalChannelPublication?.deliveryID == terminal.id })
        expectNoDifference(published.externalChannelPublication?.delivery.status, .deadLetter)

        if stage == "quota" {
            let pending = try #require(approval)
            protectedReviewID = pending.id
            barrier.arm(agentID: f.owner.id)
            f.model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
            try await waitUntil { barrier.isWaiting }
            if let hold {
                try #require(hold.isHolding)
                let durable = try #require(try hold.reviewCard(pending.id))
                expectNoDifference(durable.lifecycle, .running)
            }
        }
        switch mutation {
        case "stop": f.model.cancel()
        case "binding-ABA":
            let index = try #require(f.model.conversations.firstIndex { $0.id == conversationID })
            let binding = f.model.conversations[index].agentBinding
            f.model.conversations[index].agentBinding = nil; f.model.conversations[index].agentBinding = binding
        case "acknowledge": await f.model.acknowledgeChannelFailure(id: wake.id)
        default: f.model.renameConversation(id: conversationID, title: "Renamed failure history")
        }
        hold?.release()
        await gate.open()
        if stage == "before-tool" {
            if revoked {
                try await waitUntil { await f.probe.settingsResults.count == 1 }
                #expect(f.model.pendingAutoReviewApprovals.isEmpty)
            } else { approval = try await settingsReview(f) }
        }
        if stage == "approval", revoked, let approval {
            let deadline = ContinuousClock.now + .seconds(2)
            while f.model.pendingAutoReviewApprovals.contains(approval), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!f.model.pendingAutoReviewApprovals.contains(approval))
        }
        if stage != "quota", let approval, f.model.pendingAutoReviewApprovals.contains(approval) {
            // Cleanup a failing baseline only after recording its stale request.
            f.model.handleTranscriptCardIntent(revoked ? .rejectReview(reviewID: approval.id) : .approveReview(reviewID: approval.id))
        }
        barrier.open()
        try await waitForCompletion(f)
        try await waitUntil { await f.probe.settingsResults.count == 1 }
        let results = await f.probe.settingsResults
        expectNoDifference(results, [!revoked])
        expectNoDifference(barrier.timedOut, false)
        let finished = try #require(await f.channels.failureFollowUps().first)
        expectNoDifference(finished.status, revoked ? .cancelled : .completed)
        let settled = try #require(try await f.store.conversation(id: conversationID))
        let anchor = try #require(settled.messages.first { $0.id == wake.id })
        expectNoDifference(anchor.deliveryStatus, revoked ? .cancelled : .succeeded)
        expectNoDifference(anchor.transcriptCards, [])
        var oldReviewRow: ChatMessage?
        if let approval {
            let row = try #require(settled.messages.first { $0.transcriptCards.contains {
                if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
            } })
            let card = try #require(row.transcriptCards.first {
                if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id }; return false
            })
            expectNoDifference(card.lifecycle, revoked && stage == "approval" ? .cancelled : .approved)
            oldReviewRow = row
        }
        let durable = try AgentService(storeURL: root.appending(path: "agents.json"))
        let savedOwner = try #require(await durable.profile(id: f.owner.id))
        expectNoDifference(savedOwner.notifyOnAgentUpdates, revoked ? !enabled : enabled)
        for message in humanRows + [published] { expectNoDifference(settled.messages.first { $0.id == message.id }, message) }

        // A new native human turn has a new grant. This is deliberately not a
        // second failure wake and must not retry the original channel delivery.
        f.model.selection = conversationID; f.model.route = .conversation(conversationID)
        await f.model.refreshModels()
        #expect(f.model.selectedConversationConfigurationError == nil)
        f.model.draft = "FRESH_HUMAN_NOTIFICATION_REQUEST"; f.model.send()
        let fresh = try await settingsReview(f, after: approval?.id)
        #expect(fresh.fence.runID != wake.id)
        #expect(fresh.id != approval?.id)
        if let approval { f.model.handleTranscriptCardIntent(.approveReview(reviewID: approval.id)) }
        #expect(f.model.pendingAutoReviewApprovals.contains(fresh))
        f.model.handleTranscriptCardIntent(.approveReview(reviewID: fresh.id))
        try await waitUntil { await f.probe.settingsResults.count == 2 && !f.model.isConversationWorking(conversationID) }
        let finalResults = await f.probe.settingsResults
        expectNoDifference(finalResults, [!revoked, true])
        #expect(f.model.pendingAutoReviewApprovals.isEmpty && f.model.pendingToolApprovals.isEmpty)
        let saved = try #require(try await f.store.conversation(id: conversationID))
        for message in humanRows + [published, anchor] + [oldReviewRow].compactMap({ $0 }) {
            expectNoDifference(saved.messages.first { $0.id == message.id }, message)
        }
        expectNoDifference(saved.agentBinding, original.agentBinding)
        expectNoDifference(saved.messages.filter { $0.role == .user && $0.text == "FRESH_HUMAN_NOTIFICATION_REQUEST" }.count, 1)
        #expect(!saved.messages.contains { $0.text.contains("PRIVATE_FAILURE_SETTINGS_DRAFT") || $0.text.contains("Host failure facts") })
        let freshCard = try #require(saved.messages.flatMap(\.transcriptCards).first {
            if case .autoReview(let value) = $0.payload { return value.reviewID == fresh.id }; return false
        })
        expectNoDifference(freshCard.lifecycle, .approved)
        let reopenedAgents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try #require(await reopenedAgents.profile(id: f.owner.id))
        expectNoDifference(owner.notifyOnAgentUpdates, enabled)
        expectNoDifference(owner.instructions, initial.instructions)
        expectNoDifference(owner.providerID, initial.providerID); expectNoDifference(owner.modelID, initial.modelID)
        let snapshot = await reopenedAgents.currentSnapshot()
        expectNoDifference(snapshot.sidebarVisibility, [])
        let other = try #require(try await f.store.conversation(id: f.other.id)); expectNoDifference(other, f.other)
        expectNoDifference(f.model.agentMessages, []); #expect(f.model.runningGroups.isEmpty)
        for _ in 0..<3 { await f.model.reconcileChannelFailureFollowUps() }
        await f.channels.flush(now: date.addingTimeInterval(1_000))
        let requests = await f.probe.requests, sends = await f.probe.sends
        expectNoDifference(requests.count, 2)
        #expect(requests.allSatisfy { $0.conversationID == conversationID && $0.messages.first?.text.contains("FAILURE_ORIGINAL_PERSONA") == true })
        #expect(requests.allSatisfy { !$0.messages.contains { $0.text.contains("OTHER_CHAT_PRIVATE_HISTORY") || $0.text.contains("PRIVATE_CONNECTOR_TOKEN") } })
        #expect(requests.first?.messages.contains { $0.role == .system && $0.text == ChannelFailureFollowUpNotice.instructions } == true)
        #expect(requests.last?.messages.contains { $0.role == .system && $0.text == ChannelFailureFollowUpNotice.instructions } == false)
        expectNoDifference(sends, [f.proposal.outbound])
        let deliveries = await f.channels.deliveries(), followUps = await f.channels.failureFollowUps()
        expectNoDifference(deliveries, [terminal]); expectNoDifference(followUps, [finished])
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let persistedDeliveries = await reopened.deliveries(), persistedFollowUps = await reopened.failureFollowUps()
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970; decoder.dateDecodingStrategy = .millisecondsSince1970
        expectNoDifference(persistedDeliveries, try decoder.decode([ChannelDelivery].self, from: encoder.encode(deliveries)))
        expectNoDifference(persistedFollowUps, try decoder.decode([ChannelFailureFollowUp].self, from: encoder.encode(followUps)))
        let ledger = try StorageQuotaLedger.live(dataRoot: root), usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func presenceAndUnreadChangesDoNotRevokeOriginalPersona() async throws {
        let gate = ChannelFailureGate(); defer { Task { await gate.open() } }
        let f = try await fixture(terminalBeforeBootstrap: false, gate: gate)
        defer { try? FileManager.default.removeItem(at: f.root) }
        await deliverFailure(f); try await waitUntil { await gate.isWaiting }
        let index = try #require(f.model.agents.firstIndex { $0.id == f.owner.id })
        f.model.agents[index].status = .running; f.model.agents[index].unreadCount = 5
        f.model.agents[index].updatedAt = date.addingTimeInterval(10)
        await gate.open(); try await waitForCompletion(f)
        let records = await f.channels.failureFollowUps(), sends = await f.probe.sends
        expectNoDifference(records.first?.status, .completed); expectNoDifference(sends, [f.proposal.outbound])
        let canonical = try #require(try await f.store.conversation(id: conversationID))
        #expect(canonical.messages.contains { $0.text.hasPrefix("That Slack message was not delivered.") })
    }
}
