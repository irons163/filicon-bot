import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconAutomations
import FiliconDomain
import FiliconProviderKit
import FiliconLocalTools
import FiliconAutoReview
@testable import Filicon

private actor WorkflowDirectProbe {
    var plain: [InferenceRequest] = []
    var shared: [InferenceRequest] = []
    var finished = 0
    func plainRequest(_ request: InferenceRequest) { plain.append(request) }
    func sharedRequest(_ request: InferenceRequest) -> Int {
        shared.append(request)
        return shared.filter { $0.conversationID == request.conversationID }.count
    }
    func finish() { finished += 1 }
}
private actor WorkflowDirectGate {
    var started = false
    var open = false
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        started = true
        await withCheckedContinuation { value in
            if open { value.resume() } else { continuation = value }
        }
    }
    func release() { open = true; continuation?.resume(); continuation = nil }
}
private struct WorkflowCancellationHelper: LocalToolHelperProtocol {
    let host: LocalToolProcessHost
    let gate: WorkflowDirectGate
    var queuedRunID: UUID? = nil
    var queuedGate: WorkflowDirectGate? = nil
    func perform(_ request: LocalToolWireRequest) async -> LocalToolWireResponse { await host.perform(request) }
    func cancel(runID: UUID, generation: UUID) async {
        await host.cancel(runID: runID, generation: generation)
        if runID == queuedRunID, let queuedGate { await queuedGate.wait() }
        else { await gate.wait() }
    }
}
private struct WorkflowDirectProvider: InteractiveToolProvider {
    var supportsTools = true
    var descriptor: ProviderDescriptor {
        .init(id: "workflow-direct-fixture", displayName: "Workflow fixture", requiresAPIKey: false, supportsToolCalling: supportsTools)
    }
    let probe: WorkflowDirectProbe
    var gate: WorkflowDirectGate? = nil
    var question = false
    var silent = false
    var writeRoot: URL? = nil
    var peerID: UUID? = nil
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.plainRequest(request)
                continuation.yield(.textDelta("LEGACY_WORKFLOW"))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let index = await probe.sharedRequest(request)
                    await gate?.wait() // Deliberately ignores cancellation: host gates must reject late effects.
                    let owner = request.messages.first?.text.contains("WORKFLOW_PERSONA") == true
                    if owner, index == 1, let peerID {
                        _ = try await executeTool(.init(id: "workflow-peer", name: "SendToAgent",
                            argumentsJSON: JSONEncoder().encode(["recipientID": peerID.uuidString, "message": "Review only this explicitly delivered fixture task."])))
                    }
                    if let writeRoot {
                        _ = try await executeTool(.init(id: ToolCallID(rawValue: "workflow-write-\(index)"), name: "local__write_file",
                            argumentsJSON: JSONEncoder().encode(["root": writeRoot.path, "path": "workflow-created.txt", "content": "APPROVED_WORKFLOW_WRITE"])))
                    }
                    if question, request.messages.contains(where: { $0.role == .system && $0.text.contains("host-bound background workflow wake") }) {
                        _ = try await executeTool(.init(id: "workflow-question", name: "SendMessage",
                            argumentsJSON: Data(#"{"type":"widget","widget":{"prompt":"Choose the next step","options":[{"label":"Inspect only","value":"Inspect only"}]}}"#.utf8)))
                        Issue.record("A workflow question must suspend this turn")
                    } else if !silent {
                        _ = try await executeTool(.init(id: ToolCallID(rawValue: "workflow-publication-\(index)"), name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["text": owner ? "WORKFLOW_PUBLISHED_\(index)" : "WORKFLOW_PEER_RESULT"])))
                    }
                    continuation.yield(.usage(.init(inputTokens: 8, outputTokens: 3)))
                    continuation.yield(.textDelta("PRIVATE_WORKFLOW_DRAFT"))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
                await probe.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private actor WorkflowSettingsProbe {
    var plain: [InferenceRequest] = []
    var requests: [InferenceRequest] = []
    var results: [Bool] = []
    var priorSteps: [InferenceRequest] = []
    var priorStepResults: [Bool] = []
    func recordPlain(_ request: InferenceRequest) { plain.append(request) }
    func record(_ request: InferenceRequest) { requests.append(request) }
    func recordResult(_ succeeded: Bool) { results.append(succeeded) }
    func recordPriorStep(_ request: InferenceRequest) { priorSteps.append(request) }
    func recordPriorStepResult(_ succeeded: Bool) { priorStepResults.append(succeeded) }
}

private struct WorkflowSettingsProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "workflow-direct-fixture", displayName: "Workflow settings fixture", requiresAPIKey: false)
    let enabled: Bool
    let probe: WorkflowSettingsProbe
    let gate: WorkflowDirectGate?
    let delegatedRecipientID: UUID?
    var laterStep = false
    var backgroundKind = "workflow"
    var reasoningEfforts: Set<ReasoningEffort> = [.disabled]
    func models() async throws -> [AIModel] { [.init(id: "fixture", capabilities: .init(reasoningEfforts: reasoningEfforts))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.recordPlain(request)
                continuation.finish(throwing: ProviderError.invalidResponse)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let isPeer = request.messages.first?.text.contains("WORKFLOW_PEER_PERSONA") == true
                if laterStep, !isPeer, request.messages.last?.text.hasPrefix("WORKFLOW_TASK_0") == true {
                    await probe.recordPriorStep(request)
                    do {
                        let result = try await executeTool(.init(id: "workflow-first-step-settings", name: "update_state",
                            argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(!enabled)}".utf8)))
                        #expect(!result.isError)
                        let publication = try await executeTool(.init(id: "workflow-first-step-reply", name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["text": "WORKFLOW_SETTINGS_FIRST_STEP_RESULT"])))
                        #expect(!publication.isError)
                        await probe.recordPriorStepResult(!result.isError && !publication.isError)
                        continuation.yield(.completed(.stop)); continuation.finish()
                    } catch { await probe.recordPriorStepResult(false); continuation.finish(throwing: error) }
                    return
                }
                if let delegatedRecipientID, !isPeer {
                    do {
                        if request.messages.last?.text.hasPrefix("Incoming peer message") != true {
                            let result = try await executeTool(.init(id: "workflow-settings-delegation", name: "SendToAgent",
                                argumentsJSON: JSONEncoder().encode(["recipientID": delegatedRecipientID.uuidString,
                                    "message": "Change your own notifications: DELEGATED_WORKFLOW_SETTINGS_TASK"])))
                            #expect(!result.isError)
                        }
                        continuation.yield(.completed(.stop)); continuation.finish()
                    } catch { continuation.finish(throwing: error) }
                    return
                }
                await probe.record(request)
                // Intentionally try the real tool even after cancellation.
                // A provider that ignores Stop must not revive host authority.
                await gate?.wait()
                do {
                    #expect(request.tools.contains { $0.name == "update_state" })
                    if delegatedRecipientID == nil {
                        #expect(request.messages.contains { $0.role == .system && $0.text.contains("host-bound background \(backgroundKind) wake") })
                    } else {
                        #expect(request.messages.contains { $0.text.contains("DELEGATED_WORKFLOW_SETTINGS_TASK") })
                    }
                    let result = try await executeTool(.init(id: "workflow-notification", name: "update_state",
                        argumentsJSON: Data("{\"target\":\"settings\",\"action\":\"set\",\"notify_on_updates\":\(enabled)}".utf8)))
                    await probe.recordResult(!result.isError)
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { await probe.recordResult(false); continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Workflow direct sessions", .timeLimit(.minutes(1)))
@MainActor struct WorkflowDirectSessionTests {
    private let base = Date(timeIntervalSince1970: 1_000)
    private let connector = UUID(uuidString: "00000000-0000-0000-0000-000000000092")!
    private func fixture(trigger: AgentWorkflowTrigger = .manual, twoSteps: Bool = false, reference: Bool = false,
                         question: Bool = false, silent: Bool = false, gate: WorkflowDirectGate? = nil,
                         write: Bool = false, peer: Bool = false, addressedHistory: Bool = false,
                         root: URL? = nil, quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in },
                         runtime: LocalToolRuntime? = nil) async throws -> (URL, AppModel, AgentWorkflow, UUID, WorkflowDirectProbe) {
        let root = root ?? FileManager.default.temporaryDirectory.appending(path: "filicon-workflow-direct-\(UUID())")
        let service = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await service.create(name: "Workflow owner", instructions: "WORKFLOW_PERSONA",
            providerID: "workflow-direct-fixture", modelID: "fixture", at: base)
        try await service.applyMemoryChange(.init(operation: .write, memory: .init(accountID: "local", agentID: agent.id,
            fact: "WORKFLOW_PRIVATE_FACT", createdAt: base)), lifetime: .init())
        if peer {
            let profile = try await service.create(name: "Workflow peer", instructions: "WORKFLOW_PEER_PERSONA",
                providerID: agent.providerID, modelID: agent.modelID, at: base.addingTimeInterval(1))
            try await service.applyMemoryChange(.init(operation: .write, memory: .init(accountID: "local", agentID: profile.id,
                fact: "WORKFLOW_PEER_PRIVATE_FACT", createdAt: base)), lifetime: .init())
        }
        let recipes = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        if reference { _ = try await recipes.create(.init(id: "referenced", name: "Reviewed reference", steps: [.prompt("REVIEWED_REFERENCE_BODY")])) }
        let first = reference ? "WORKFLOW_TASK_0 sand-workflow:referenced" : "WORKFLOW_TASK_0"
        let saved = try await recipes.create(.init(id: "primary", agentID: agent.id, name: "Reviewed workflow",
            isEnabled: false, trigger: trigger, steps: [.prompt(first)] + (twoSteps ? [.prompt("WORKFLOW_TASK_1")] : [])))
        var conversation = Conversation(id: UUID(uuidString: "00000000-0000-0000-0000-000000000093")!, title: "Reviewed workflow conversation",
            providerID: agent.providerID, modelID: agent.modelID, messages: [.init(role: .user, text: "WORKFLOW_REVIEWED_HISTORY", createdAt: base)], updatedAt: base)
        conversation.agentBinding = .init(accountID: "local", agentID: agent.id)
        if addressedHistory { DirectMessageAddressing.assignMissing(in: &conversation) }
        let unrelated = Conversation(title: "Other", messages: [.init(role: .user, text: "WORKFLOW_UNRELATED_SECRET", createdAt: base)])
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([conversation, unrelated])
        let model: AppModel
        if let runtime {
            model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime,
                quotaFaultInjector: quotaFaultInjector)
        } else if write {
            let generation = UUID(), key = LocalToolRuntime.randomSessionKey(), authenticator = LocalSessionAuthenticator(sessionKey: key)
            let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
                authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
            let runtime = LocalToolRuntime(workspaceStore: WorkspaceAuthorizationStore(fileURL: root.appending(path: "bookmarks.json")),
                generation: generation, sessionKey: key, helper: host)
            model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, localToolRuntime: runtime,
                quotaFaultInjector: quotaFaultInjector)
            _ = try await runtime.workspaceStore.authorize(root)
            try await model.localToolPermissionPolicy.setChoice(.ask, for: .writeFile)
        } else { model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: quotaFaultInjector) }
        let probe = WorkflowDirectProbe()
        await model.registry.register(WorkflowDirectProvider(probe: probe, gate: gate, question: question, silent: silent, writeRoot: write ? root : nil))
        await model.bootstrap()
        model.setWorkflowRuntimeActive(false)
        await model.setAutomationRuntimeActive(false)
        await model.setWorkflowEnabled(id: saved.id, enabled: true)
        let workflow = try #require(model.workflows.first { $0.id == saved.id })
        try await model.loadAllMessages(for: conversation.id)
        model.selectRoute(.conversation(conversation.id))
        return (root, model, workflow, conversation.id, probe)
    }
    private func approve(_ model: AppModel, workflow: AgentWorkflow, id: UUID, memory: Bool = false) async throws {
        let edit = try #require(model.beginWorkflowDirectSessionEdit(workflow))
        try #require(await model.saveWorkflowDirectSession(edit, conversationID: id, memoryAccess: memory ? .savedFacts : .none))
    }
    private func eventually(sourceLocation: SourceLocation = #_sourceLocation,
                            _ condition: () async -> Bool) async throws {
        for _ in 0..<800 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Workflow did not reach the expected boundary", sourceLocation: sourceLocation)
        throw WorkflowDirectSessionError.unavailable
    }

    @Test(arguments: ["manual", "schedule"])
    func restartedWorkflowWaitsForPredecessorCancellationCleanup(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry)
    }

    @Test(arguments: ["manual", "schedule"])
    func restartedRoutineWaitsForPredecessorCancellationCleanup(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: "routine-" + entry)
    }

    @Test(arguments: ["queued-cleanup", "cancel-workflow", "account"])
    func waitingWorkflowRechecksQueuedCleanupAndRevocation(action: String) async throws {
        try await exerciseRestartAfterCancellation(entry: "manual", action: action)
    }

    @Test(arguments: ["manual", "schedule"], ["definition-aba", "enabled-aba"])
    func waitingWorkflowCannotResumeAfterItsDefinitionWasChangedAndRestored(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: change)
    }

    @Test(arguments: ["manual", "schedule"])
    func waitingWorkflowCannotResumeAfterItsReferenceWasChangedAndRestored(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: "reference-aba")
    }

    @Test(arguments: ["manual", "schedule"])
    func waitingWorkflowSurvivesUnrelatedDefinitionChanges(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: "unrelated-definition")
    }

    @Test(arguments: ["manual", "schedule"], ["persona-aba", "model-aba", "archive-aba"])
    func waitingWorkflowCannotResumeAfterPrivateIdentityWasChangedAndRestored(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: change)
    }

    @Test(arguments: ["manual", "schedule"], ["persona-aba", "model-aba", "archive-aba"])
    func waitingRoutineCannotResumeAfterPrivateIdentityWasChangedAndRestored(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: "routine-" + entry, action: change)
    }

    @Test(arguments: ["manual", "schedule", "routine-manual", "routine-schedule"])
    func waitingBackgroundTurnSurvivesPresenceAndUnreadUpdates(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: "presence")
    }

    @Test(arguments: ["manual", "schedule", "routine-manual", "routine-schedule"])
    func replacingSessionConsentRejectsTheWaitingRunButAllowsAFreshRun(entry: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: "session-regrant")
    }

    @Test(arguments: ["manual", "schedule"], ["chat-binding-aba", "chat-provider-aba", "chat-model-aba", "chat-reasoning-aba", "chat-hidden-aba"])
    func waitingWorkflowCannotResumeAfterChatIdentityWasChangedAndRestored(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: change)
    }

    @Test(arguments: ["manual", "schedule"], ["chat-binding-aba", "chat-provider-aba", "chat-model-aba", "chat-reasoning-aba", "chat-hidden-aba"])
    func waitingRoutineCannotResumeAfterChatIdentityWasChangedAndRestored(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: "routine-" + entry, action: change)
    }

    @Test(arguments: ["manual", "schedule", "routine-manual", "routine-schedule"], ["chat-rename", "chat-paged-away", "other-chat-identity"])
    func waitingBackgroundTurnSurvivesUnchangedOrUnrelatedChatIdentity(entry: String, change: String) async throws {
        try await exerciseRestartAfterCancellation(entry: entry, action: change)
    }

    private func routineHistory(in root: URL, id: UUID) throws -> [AutomationRun] {
        struct History: Decodable { let runs: [AutomationRun] }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .millisecondsSince1970
        let snapshot = try decoder.decode(History.self, from: Data(contentsOf: root.appending(path: "automations.json")))
        return snapshot.runs.filter { $0.automationID == id }
    }

    private func exerciseRestartAfterCancellation(entry: String, action: String = "resume") async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-workflow-cancellation-\(UUID())")
        let oldGate = WorkflowDirectGate(), cleanupGate = WorkflowDirectGate(), queuedGate = WorkflowDirectGate()
        defer {
            Task { await oldGate.release(); await cleanupGate.release(); await queuedGate.release() }
            try? FileManager.default.removeItem(at: root)
        }
        let generation = UUID(), key = LocalToolRuntime.randomSessionKey()
        let authenticator = LocalSessionAuthenticator(sessionKey: key)
        let host = LocalToolProcessHost(generation: generation, requiresPermissionReceipts: true,
            authenticate: { _ in true }, verifyReceipt: { authenticator.verify($0) })
        let queuedRunID = UUID()
        let runtime = LocalToolRuntime(workspaceStore: WorkspaceAuthorizationStore(fileURL: root.appending(path: "bookmarks.json")),
            generation: generation, sessionKey: key, helper: WorkflowCancellationHelper(host: host, gate: cleanupGate,
                queuedRunID: queuedRunID, queuedGate: queuedGate))
        let (_, model, workflow, id, oldProbe) = try await fixture(trigger: entry == "schedule" ? .schedule("@hourly") : .manual,
            reference: action == "reference-aba", gate: oldGate, addressedHistory: true, root: root, runtime: runtime)
        var initial = try #require(model.agents.first { $0.id == workflow.agentID })
        initial.notifyOnAgentUpdates = false
        #expect(await model.updateAgent(initial))
        try await approve(model, workflow: workflow, id: id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let original = try #require(try await store.conversation(id: id))
        let peers = try await store.load().filter { $0.id != id }
        let owner = try #require(workflow.agentID)
        if action == "unrelated-definition" {
            let independent = AgentWorkflow(id: "independent", agentID: owner, name: "Independent workflow",
                steps: [.prompt("Independent original task")])
            #expect(await model.saveWorkflow(independent))
        }
        let routine: Automation?
        if entry.hasPrefix("routine-") {
            await model.createAutomation(agentID: owner, name: "Restart after old cleanup", prompt: "RESTART_ROUTINE_SETTINGS",
                trigger: .cron(expression: "@hourly", timeZoneIdentifier: "UTC"))
            let value = try #require(model.automations.first { $0.name == "Restart after old cleanup" })
            let edit = try #require(model.beginRoutineDirectSessionEdit(value))
            try #require(await model.saveRoutineDirectSession(edit, conversationID: id, memoryAccess: .none))
            routine = value
        } else { routine = nil }
        _ = try await runtime.workspaceStore.authorize(root)
        _ = try await runtime.perform(operation: .listDirectory(root: root.path, relativePath: "."),
            conversationID: id, agentID: owner, runID: UUID(), toolCallID: "old-workflow-local-read")
        let old = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { old.cancel() }
        try await eventually { await oldGate.started }
        model.cancel()
        try await eventually { await cleanupGate.started }
        await oldGate.release()
        await old.value
        try await eventually { await oldProbe.finished == 1 }
        let retired = try #require(await model.workflowService?.runs(workflowID: workflow.id).first)
        #expect(retired.status == .cancelled)
        let retiredRows = try #require(try await store.conversation(id: id)).messages
        let probe = WorkflowSettingsProbe()
        await model.registry.register(WorkflowSettingsProvider(enabled: true, probe: probe, gate: nil, delegatedRecipientID: nil,
            backgroundKind: routine == nil ? "workflow" : "routine",
            reasoningEfforts: action == "chat-reasoning-aba" ? [.disabled, .high] : [.disabled]))
        if action == "chat-reasoning-aba" { await model.refreshModels(forceRefresh: true) }
        let due: Date
        if let routine { due = try #require(routine.nextRunAt) }
        else { due = entry == "schedule" ? try #require(model.workflowNextRuns["@hourly"]) : base }
        var finished = false
        let work = Task {
            if let routine {
                if entry == "routine-schedule" { await model.runAutomationScheduleTick(at: due) }
                else { await model.runAutomationNow(id: routine.id) }
            } else if entry == "schedule" { await model.runWorkflowScheduleTick(now: due) }
            else { await model.runWorkflowNow(id: workflow.id) }
            finished = true
        }
        defer { work.cancel() }
        try await eventually {
            if let routine { return (try? routineHistory(in: root, id: routine.id).count) == 1 }
            return await model.workflowService?.runs(workflowID: workflow.id).count == 2
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await probe.requests.isEmpty)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        if action == "queued-cleanup" {
            _ = try await runtime.perform(operation: .listDirectory(root: root.path, relativePath: "."),
                conversationID: id, agentID: owner, runID: queuedRunID, toolCallID: "later-queued-local-read")
            model.cancel()
        } else if action == "cancel-workflow" { await model.cancelWorkflow(id: workflow.id) }
        else if action == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "isolated-cancellation-account") }
        else if ["chat-binding-aba", "chat-provider-aba", "chat-model-aba", "chat-reasoning-aba", "chat-hidden-aba"].contains(action) {
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            let original = model.conversations[index]
            if action == "chat-binding-aba" {
                model.conversations[index].agentBinding = nil
                #expect(model.conversations[index].agentBinding == nil)
                model.conversations[index].agentBinding = original.agentBinding
            } else if action == "chat-provider-aba" {
                model.conversations[index].providerID = "temporary-chat-provider"
                #expect(model.conversations[index].providerID != original.providerID)
                model.conversations[index].providerID = original.providerID
            } else if action == "chat-model-aba" {
                model.conversations[index].modelID = "temporary-chat-model"
                #expect(model.conversations[index].modelID != original.modelID)
                model.conversations[index].modelID = original.modelID
            } else if action == "chat-hidden-aba" {
                model.conversations[index].hiddenAt = base
                #expect(model.conversations[index].hiddenAt != original.hiddenAt)
                model.conversations[index].hiddenAt = original.hiddenAt
            } else {
                let ledger = try StorageQuotaLedger.live(dataRoot: root)
                let generation = try #require(await ledger.record(scope: "conversation", key: id.uuidString)).generation
                model.setReasoningEffort(.high)
                #expect(model.conversations[index].reasoningEffort == .high)
                model.setReasoningEffort(original.reasoningEffort)
                #expect(model.conversations[index].reasoningEffort == original.reasoningEffort)
                // Both native setters enqueue their own durable save. Do not
                // tear down this fixture while the restored metadata is saving.
                try await eventually {
                    // live() opens a snapshot; each poll must read a fresh one.
                    guard let latest = try? StorageQuotaLedger.live(dataRoot: root),
                          let canonical = try? await store.conversation(id: id) else { return false }
                    let record = await latest.record(scope: "conversation", key: id.uuidString)
                    let usage = await latest.usage()
                    return record?.generation == generation + 2 && usage.reservationCount == 0
                        && canonical.reasoningEffort == original.reasoningEffort
                }
            }
            let profile = try #require(model.agents.first { $0.id == owner })
            if let routine {
                let binding = try #require(model.automationDirectBindings.first { $0.automationID == routine.id })
                #expect(binding.matches(automation: routine, accountID: "local", conversation: model.conversations[index], profile: profile))
            } else {
                let binding = try #require(model.workflowDirectBindings.first { $0.workflowID == workflow.id })
                #expect(binding.matchesIdentity(accountID: "local", conversation: model.conversations[index], profile: profile))
            }
        }
        else if action == "chat-rename" {
            let title = "User rename while predecessor cleanup is held"
            model.renameConversation(id: id, title: title)
            try await eventually {
                guard (try? await store.conversation(id: id)?.title) == title,
                      let ledger = try? StorageQuotaLedger.live(dataRoot: root) else { return false }
                let usage = await ledger.usage()
                return usage.reservationCount == 0
            }
        }
        else if action == "chat-paged-away" {
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            let original = model.conversations[index]
            model.conversations.remove(at: index)
            #expect(!model.conversations.contains { $0.id == id })
            model.conversations.insert(original, at: min(index, model.conversations.count))
        }
        else if action == "other-chat-identity" {
            let index = try #require(model.conversations.firstIndex { $0.id != id })
            let original = model.conversations[index].reasoningEffort
            model.conversations[index].reasoningEffort = .high
            #expect(model.conversations[index].reasoningEffort != original)
            model.conversations[index].reasoningEffort = original
        }
        else if ["persona-aba", "model-aba", "archive-aba", "presence"].contains(action) {
            let original = try #require(model.agents.first { $0.id == owner })
            if action == "archive-aba" {
                await model.archiveAgent(id: owner)
                await model.restoreAgent(id: owner)
            } else {
                var changed = original
                if action == "persona-aba" { changed.instructions += "\nTemporary private persona while waiting" }
                else if action == "model-aba" { changed.modelID = "temporary-workflow-model" }
                else { changed.status = .offline; changed.unreadCount += 7 }
                #expect(await model.updateAgent(changed))
                if action != "presence" { #expect(await model.updateAgent(original)) }
            }
            let profiles = try AgentService(storeURL: root.appending(path: "agents.json"))
            let restored = try #require(await profiles.profile(id: owner))
            let canonical = try #require(try await store.conversation(id: id))
            if let routine {
                let binding = try #require(model.automationDirectBindings.first { $0.automationID == routine.id })
                #expect(binding.matches(automation: routine, accountID: "local", conversation: canonical, profile: restored))
            } else {
                let binding = try #require(model.workflowDirectBindings.first { $0.workflowID == workflow.id })
                #expect(binding.matches(workflow: workflow, references: [], accountID: "local", conversation: canonical, profile: restored))
            }
        }
        else if action == "session-regrant" {
            if let routine {
                let original = try #require(model.automationDirectBindings.first { $0.automationID == routine.id })
                await model.revokeRoutineDirectSession(original)
                let edit = try #require(model.beginRoutineDirectSessionEdit(routine))
                try #require(await model.saveRoutineDirectSession(edit, conversationID: id, memoryAccess: .none))
                let replacement = try #require(model.automationDirectBindings.first { $0.automationID == routine.id })
                #expect(replacement.id != original.id && replacement.definitionDigest == original.definitionDigest
                    && replacement.identityDigest == original.identityDigest)
            } else {
                let original = try #require(model.workflowDirectBindings.first { $0.workflowID == workflow.id })
                await model.revokeWorkflowDirectSession(original)
                try await approve(model, workflow: workflow, id: id)
                let replacement = try #require(model.workflowDirectBindings.first { $0.workflowID == workflow.id })
                #expect(replacement.id != original.id && replacement.definitionDigest == original.definitionDigest
                    && replacement.identityDigest == original.identityDigest)
            }
        }
        else if ["definition-aba", "enabled-aba", "reference-aba", "unrelated-definition"].contains(action) {
            if action == "definition-aba" {
                var changed = workflow; changed.steps = [.prompt("Changed while old cleanup is held")]
                #expect(await model.saveWorkflow(changed, replacingID: workflow.id))
                #expect(await model.saveWorkflow(workflow, replacingID: workflow.id))
            } else if action == "enabled-aba" {
                await model.setWorkflowEnabled(id: workflow.id, enabled: false)
                await model.setWorkflowEnabled(id: workflow.id, enabled: true)
            } else {
                let changedID = action == "reference-aba" ? "referenced" : "independent"
                let original = try #require(model.workflows.first { $0.id == changedID })
                var changed = original; changed.steps = [.prompt("Changed while another workflow is waiting")]
                #expect(await model.saveWorkflow(changed, replacingID: changedID))
                if action == "reference-aba" { #expect(await model.saveWorkflow(original, replacingID: changedID)) }
            }
            let restored = try #require(model.workflows.first { $0.id == workflow.id })
            let binding = try #require(model.workflowDirectBindings.first { $0.workflowID == workflow.id })
            let canonical = try #require(try await store.conversation(id: id))
            let profiles = try AgentService(storeURL: root.appending(path: "agents.json"))
            let profile = try #require(await profiles.profile(id: owner))
            let references = try AgentWorkflowReferenceResolver.resolve(in: restored, library: model.workflows)
            #expect(binding.matches(workflow: restored, references: references, accountID: "local", conversation: canonical, profile: profile))
        }
        await cleanupGate.release()
        if action == "queued-cleanup" {
            try await eventually { await queuedGate.started }
            try await Task.sleep(for: .milliseconds(50))
            #expect(await probe.requests.isEmpty)
            #expect(model.pendingAutoReviewApprovals.isEmpty)
            await queuedGate.release()
        }
        try await eventually { finished || model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" } }
        if let pending = model.pendingAutoReviewApprovals.first(where: { $0.action.context.metadata["tool"] == "update_state" }) {
            model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
        }
        await work.value
        let runs = try #require(await model.workflowService?.runs(workflowID: workflow.id))
        let sessionChanged = action == "session-regrant"
        let revoked = ["cancel-workflow", "account", "definition-aba", "enabled-aba", "reference-aba", "persona-aba", "model-aba", "archive-aba", "session-regrant", "chat-binding-aba", "chat-provider-aba", "chat-model-aba", "chat-reasoning-aba", "chat-hidden-aba"].contains(action)
        let deniedRunID: UUID
        if let routine {
            let history = try routineHistory(in: root, id: routine.id)
            let fresh = try #require(history.first)
            deniedRunID = fresh.id
            #expect(history.count == 1)
            if sessionChanged { #expect([.error, .cancelled].contains(fresh.status)) }
            else { #expect(fresh.status == (revoked ? .cancelled : .ok)) }
            #expect(fresh.trigger == (entry == "routine-schedule" ? .schedule : .manual))
            #expect(runs == [retired])
        } else {
            let fresh = try #require(runs.first { $0.id != retired.id })
            deniedRunID = fresh.id
            if sessionChanged { #expect([.failed, .cancelled].contains(fresh.status)) }
            else { #expect(fresh.status == (revoked ? .cancelled : .succeeded)) }
            #expect(fresh.origin == (entry == "schedule" ? .trigger("schedule:@hourly") : .manual))
        }
        #expect(runs.first { $0.id == retired.id } == retired)
        #expect(await probe.results == (revoked ? [] : [true]))
        #expect(await probe.requests.count == (revoked ? 0 : 1))
        #expect(await probe.plain.isEmpty)
        #expect(model.pendingAutoReviewApprovals.isEmpty && !model.isConversationWorking(id))
        let saved = try #require(try await store.conversation(id: id))
        for row in retiredRows { expectNoDifference(saved.messages.first { $0.id == row.id }, row) }
        for row in original.messages { expectNoDifference(saved.messages.first { $0.id == row.id }, row) }
        for peer in peers {
            let savedPeer = try await store.conversation(id: peer.id)
            expectNoDifference(savedPeer, peer)
        }
        let profile = try await AgentService(storeURL: root.appending(path: "agents.json")).profile(id: owner)
        #expect(profile?.notifyOnAgentUpdates == !revoked)
        #expect(profile?.instructions == initial.instructions)
        let ledger = try StorageQuotaLedger.live(dataRoot: root), usage = await ledger.usage()
        #expect(usage.reservationCount == 0)
        if sessionChanged {
            #expect(!saved.messages.contains { $0.id == deniedRunID })
            let due: Date
            if let routine { due = try #require(model.automations.first { $0.id == routine.id }?.nextRunAt) }
            else { due = entry == "schedule" ? try #require(model.workflowNextRuns["@hourly"]) : base }
            let recovery = Task {
                if let routine {
                    if entry == "routine-schedule" { await model.runAutomationScheduleTick(at: due) }
                    else { await model.runAutomationNow(id: routine.id) }
                } else if entry == "schedule" { await model.runWorkflowScheduleTick(now: due) }
                else { await model.runWorkflowNow(id: workflow.id) }
            }
            defer { recovery.cancel() }
            try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" } }
            let pending = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" })
            model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
            await recovery.value
            if let routine {
                let history = try routineHistory(in: root, id: routine.id)
                #expect(history.count == 2 && history.contains { $0.id != deniedRunID && $0.status == .ok })
            } else {
                let current = try #require(await model.workflowService?.runs(workflowID: workflow.id))
                #expect(current.count == 3 && current.contains { $0.id != retired.id && $0.id != deniedRunID && $0.status == .succeeded })
            }
            let requests = await probe.requests, results = await probe.results, plain = await probe.plain
            #expect(requests.count == 1 && results == [true] && plain.isEmpty)
            let restored = try #require(try await store.conversation(id: id))
            #expect(!restored.messages.contains { $0.id == deniedRunID })
            for row in saved.messages { expectNoDifference(restored.messages.first { $0.id == row.id }, row) }
            let updatedProfiles = try AgentService(storeURL: root.appending(path: "agents.json"))
            let updated = await updatedProfiles.profile(id: owner)
            #expect(updated?.notifyOnAgentUpdates == true && updated?.instructions == initial.instructions)
            let settledLedger = try StorageQuotaLedger.live(dataRoot: root)
            let usage = await settledLedger.usage()
            #expect(usage.reservationCount == 0 && model.pendingAutoReviewApprovals.isEmpty && !model.isConversationWorking(id))
        }
    }
    @Test(arguments: [false, true])
    func everyStepUsesReviewedHistoryToolsAndIndependentMemory(memory: Bool) async throws {
        let (root, model, workflow, id, probe) = try await fixture(twoSteps: true, reference: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id, memory: memory)
        await model.runWorkflowNow(id: workflow.id)
        let run = try #require(model.workflowRuns.first { $0.workflowID == workflow.id })
        expectNoDifference(run.status, .succeeded)
        expectNoDifference(run.outputs, ["WORKFLOW_PUBLISHED_1", "WORKFLOW_PUBLISHED_2"])
        let requests = await probe.shared, plain = await probe.plain
        expectNoDifference(requests.count, 2); expectNoDifference(plain.count, 0)
        for request in requests {
            expectNoDifference(request.conversationID, id)
            let text = request.messages.map(\.text).joined(separator: "\n")
            #expect(text.contains("WORKFLOW_REVIEWED_HISTORY"))
            #expect(!text.contains("WORKFLOW_UNRELATED_SECRET") && !text.contains("PRIVATE_WORKFLOW_DRAFT"))
            expectNoDifference(text.contains("WORKFLOW_PRIVATE_FACT"), memory)
        }
        #expect(requests[0].messages.map(\.text).joined().contains("REVIEWED_REFERENCE_BODY"))
        #expect(requests[1].messages.last?.text.contains("WORKFLOW_PUBLISHED_1") == true)
        let durable = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        #expect(durable.messages.contains { $0.id == run.id && $0.text == "WORKFLOW_PUBLISHED_1" })
        #expect(!durable.messages.contains { $0.role == .user && $0.text.contains("WORKFLOW_TASK") })
        #expect(!durable.messages.contains { $0.text.contains("PRIVATE_WORKFLOW_DRAFT") })
        #expect(!model.isConversationWorking(id))
    }
    @Test(arguments: ["event", "schedule", "replay"])
    func allOtherEntryPointsUseSameReviewedSession(entry: String) async throws {
        let trigger: AgentWorkflowTrigger = entry == "event" ? .event("connector:\(connector.uuidString.lowercased()):fixture") : .schedule("@hourly")
        let (root, model, workflow, id, probe) = try await fixture(trigger: trigger)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        if entry == "event" {
            await model.dispatchWorkflowAuthenticatedEvent(.init(connectorID: connector, kind: "fixture", externalEventID: "fixture-1", payloadJSON: Data("{}".utf8), occurredAt: base))
        } else if entry == "schedule" {
            let due = try #require(model.workflowNextRuns["@hourly"])
            await model.runWorkflowScheduleTick(now: due)
        } else {
            await model.runWorkflowNow(id: workflow.id)
            let original = try #require(model.workflowRuns.first)
            await model.replayWorkflowRun(id: original.id)
            #expect(model.workflowRuns.contains { $0.origin == .replay(original.id) && $0.status == .succeeded })
        }
        let requests = await probe.shared, plain = await probe.plain
        expectNoDifference(requests.count, entry == "replay" ? 2 : 1); expectNoDifference(plain.count, 0)
        #expect(model.workflowRuns.allSatisfy { $0.status == .succeeded })
        #expect(requests.allSatisfy { $0.conversationID == id })
    }
    @Test func unreviewedWorkflowDoesNotReadConversationAndRevocationRestoresTextOnly() async throws {
        let (root, model, workflow, id, probe) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.runWorkflowNow(id: workflow.id)
        try await approve(model, workflow: workflow, id: id)
        await model.revokeWorkflowDirectSession(try #require(model.workflowDirectBindings.first))
        await model.runWorkflowNow(id: workflow.id)
        let plain = await probe.plain, shared = await probe.shared
        expectNoDifference(shared.count, 0); expectNoDifference(plain.count, 2)
        #expect(plain.allSatisfy { !$0.messages.map(\.text).joined().contains("WORKFLOW_REVIEWED_HISTORY") })
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.map(\.text), ["WORKFLOW_REVIEWED_HISTORY"])
    }
    @Test(arguments: ["definition", "reference", "account", "persona", "binding", "busy", "provider"])
    func staleOrBusyGrantNeverFallsBack(change: String) async throws {
        let (root, model, workflow, id, probe) = try await fixture(reference: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        switch change {
        case "definition": await model.setWorkflowEnabled(id: workflow.id, enabled: false)
        case "reference":
            var reference = try #require(model.workflows.first { $0.id == "referenced" })
            reference.steps = [.prompt("UNREVIEWED_REFERENCE")]; #expect(await model.saveWorkflow(reference, replacingID: reference.id))
        case "account": model.settings.accountScope = "other"
        case "persona":
            var profile = try #require(model.agents.first { $0.id == workflow.agentID })
            profile.instructions = "UNREVIEWED_PERSONA"; #expect(await model.updateAgent(profile))
        case "binding":
            let index = try #require(model.conversations.firstIndex { $0.id == id })
            model.conversations[index].agentBinding = .init(accountID: "other", agentID: try #require(workflow.agentID))
        case "busy": model.running.insert(id)
        default: await model.registry.register(WorkflowDirectProvider(supportsTools: false, probe: probe))
        }
        await model.runWorkflowNow(id: workflow.id)
        expectNoDifference(model.workflowRuns.first?.status, .failed)
        let plain = await probe.plain, shared = await probe.shared
        expectNoDifference(plain.count, 0); expectNoDifference(shared.count, 0)
    }
    @Test func changingAReferenceWhileReviewIsOpenCannotSaveConsent() async throws {
        let (root, model, workflow, id, _) = try await fixture(reference: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let edit = try #require(model.beginWorkflowDirectSessionEdit(workflow))
        var reference = try #require(model.workflows.first { $0.id == "referenced" })
        reference.steps = [.prompt("CHANGED_AFTER_REVIEW")]; #expect(await model.saveWorkflow(reference, replacingID: reference.id))
        #expect(await model.saveWorkflowDirectSession(edit, conversationID: id, memoryAccess: .savedFacts) == false)
        #expect(model.workflowDirectBindings.isEmpty)
    }
    @Test(arguments: ["reasoning", "provider", "binding"])
    func queuedProjectionRestoreCannotHideAStaleReview(change: String) async throws {
        let (root, model, workflow, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let edit = try #require(model.beginWorkflowDirectSessionEdit(workflow))
        let index = try #require(model.conversations.firstIndex { $0.id == id })
        let originalProjection = model.conversations
        switch change {
        case "reasoning": model.conversations[index].reasoningEffort = .high
        case "provider": model.conversations[index].providerID = "other-fixture"
        default: model.conversations[index].agentBinding = .init(accountID: "other", agentID: try #require(workflow.agentID))
        }
        let restore = Task { @MainActor in model.conversations = originalProjection }
        #expect(await model.saveWorkflowDirectSession(edit, conversationID: id, memoryAccess: .savedFacts) == false)
        await restore.value
        expectNoDifference(model.workflowDirectBindings, [])
        let stored = try await WorkflowDirectSessionBindingStore(url: root.appending(path: "workflow-direct-sessions.json")).list()
        expectNoDifference(stored, [])
    }
    @Test func anotherAccountCannotReplaceOrRevokeTheReviewedSession() async throws {
        let (root, model, workflow, id, _) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        let original = try #require(model.workflowDirectBindings.first)
        model.settings.accountScope = "other"
        let edit = try #require(model.beginWorkflowDirectSessionEdit(workflow))
        #expect(await model.saveWorkflowDirectSession(edit, conversationID: id, memoryAccess: .savedFacts) == false)
        expectNoDifference(model.workflowError, WorkflowDirectSessionError.anotherAccount.rawValue)
        await model.revokeWorkflowDirectSession(original)
        let persisted = try await WorkflowDirectSessionBindingStore(url: root.appending(path: "workflow-direct-sessions.json")).list()
        expectNoDifference(persisted, [original])
    }
    @Test func questionStopsLaterStepsAndHumanReplyIsNotAnotherWorkflowWake() async throws {
        let (root, model, workflow, id, probe) = try await fixture(twoSteps: true, question: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        await model.runWorkflowNow(id: workflow.id)
        expectNoDifference(model.workflowRuns.first?.status, .waitingForReply)
        let row = try #require(model.conversations.first { $0.id == id }?.messages.first { $0.transcriptCards.contains { $0.directQuestion?.isPending == true } })
        let card = try #require(row.transcriptCards.first { $0.directQuestion?.isPending == true })
        await model.runWorkflowNow(id: workflow.id)
        expectNoDifference(model.workflowRuns.first?.status, .failed)
        let before = await probe.shared.count
        expectNoDifference(before, 1)
        await model.directQuestionAnswered(conversationID: id, messageID: row.id, cardID: card.id, answer: .option(0))
        try await eventually { !model.isConversationWorking(id) }
        let requests = await probe.shared
        expectNoDifference(requests.count, 2)
        #expect(!requests.last!.messages.contains { $0.role == .system && $0.text.contains("host-bound background workflow wake") })
        #expect(!requests.last!.messages.last!.text.contains("WORKFLOW_TASK_1"))
        #expect(model.workflowRuns.contains { $0.status == .waitingForReply })
    }
    @Test(arguments: ["stop", "account", "definition", "reference", "revoke", "delete"])
    func lateProviderCannotPublishOrExecuteNextStep(change: String) async throws {
        let gate = WorkflowDirectGate()
        let (root, model, workflow, id, probe) = try await fixture(twoSteps: true, reference: true, gate: gate)
        defer { try? FileManager.default.removeItem(at: root) }
        defer { Task { await gate.release() } }
        try await approve(model, workflow: workflow, id: id)
        let work = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { work.cancel() }
        try await eventually { await gate.started }
        switch change {
        case "stop": model.cancel()
        case "account": await model.cancelAutoReviewApprovals(nextAccountID: "other")
        case "definition": await model.setWorkflowEnabled(id: workflow.id, enabled: false)
        case "reference":
            var reference = try #require(model.workflows.first { $0.id == "referenced" })
            reference.steps = [.prompt("NEW_REFERENCE")]; #expect(await model.saveWorkflow(reference, replacingID: reference.id))
        case "revoke": await model.revokeWorkflowDirectSession(try #require(model.workflowDirectBindings.first))
        default: model.deleteConversation(id: id)
        }
        await gate.release(); await work.value
        try await eventually { await probe.finished == 1 }
        let history = await model.workflowService?.runs(workflowID: workflow.id)
        expectNoDifference(history?.first?.status, .cancelled)
        let count = await probe.shared.count
        expectNoDifference(count, 1)
        #expect(!model.conversations.flatMap(\.messages).contains { $0.text.hasPrefix("WORKFLOW_PUBLISHED_") })
        #expect(!model.isConversationWorking(id))
        if change == "delete" {
            let saved = try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id)
            expectNoDifference(saved, nil)
        }
    }
    @Test(arguments: [false, true])
    func localWriteNeedsBothExistingApprovalsAndRealRunIdentity(allow: Bool) async throws {
        let (root, model, workflow, id, _) = try await fixture(write: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        await model.setAutoReviewEnabled(true)
        let work = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { work.cancel() }
        try await eventually { !model.pendingAutoReviewApprovals.isEmpty }
        let review = try #require(model.pendingAutoReviewApprovals.first)
        let run = try #require(await model.workflowService?.runs(workflowID: workflow.id).first)
        expectNoDifference(review.fence.runID, run.id)
        expectNoDifference(review.action.context.conversationID, id)
        let target = root.appending(path: "workflow-created.txt")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        model.handleTranscriptCardIntent(.approveReview(reviewID: review.id))
        try await eventually { !model.pendingToolApprovals.isEmpty }
        let permission = try #require(model.pendingToolApprovals.first)
        expectNoDifference(permission.conversationID, id)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        model.resolveLocalToolApproval(id: permission.id, allowed: allow)
        await work.value
        expectNoDifference(model.workflowRuns.first?.status, .succeeded)
        expectNoDifference(FileManager.default.fileExists(atPath: target.path), allow)
        if allow { expectNoDifference(try String(contentsOf: target, encoding: .utf8), "APPROVED_WORKFLOW_WRITE") }
        expectNoDifference(model.conversations.first { $0.id == id }?.messages.flatMap(\.toolActivities).first { $0.name == "local__write_file" }?.status, allow ? .succeeded : .failed)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.pendingToolApprovals.isEmpty)
    }
    @Test(arguments: [false, true])
    func peerNeedsApprovalAndCannotBorrowWorkflowMemoryConsent(allow: Bool) async throws {
        let (root, model, workflow, id, probe) = try await fixture(peer: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try #require(model.agents.first { $0.name == "Workflow peer" })
        await model.registry.register(WorkflowDirectProvider(probe: probe, peerID: peer.id))
        try await approve(model, workflow: workflow, id: id, memory: true)
        await model.setAutoReviewEnabled(true)
        let work = Task { await model.runWorkflowNow(id: workflow.id) }
        defer { work.cancel() }
        try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "SendToAgent" } }
        let pending = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "SendToAgent" })
        expectNoDifference(pending.action.target, .recipient(identifier: peer.id.uuidString))
        model.handleTranscriptCardIntent(allow ? .approveReview(reviewID: pending.id) : .rejectReview(reviewID: pending.id))
        await work.value
        expectNoDifference(model.workflowRuns.first?.status, .succeeded)
        let requests = await probe.shared.filter { $0.messages.first?.text.contains("WORKFLOW_PEER_PERSONA") == true }
        expectNoDifference(requests.count, allow ? 1 : 0)
        #expect(requests.allSatisfy { !$0.messages.map(\.text).joined().contains("WORKFLOW_PEER_PRIVATE_FACT") })
    }
    @Test(arguments: ["manual", "event", "schedule", "replay"], ["stop", "rename"].flatMap { mutation in
        ["before-tool", "approval", "quota"].flatMap { stage in [false, true].map { (mutation, stage, $0) } }
    })
    func workflowNotificationSettingsKeepOriginalLifetime(entry: String,
        scenario: (mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseWorkflowNotificationSettings(entry: entry, mutation: scenario.mutation,
            stage: scenario.stage, enabled: scenario.enabled)
    }

    @Test(arguments: ["manual", "event", "schedule", "replay"], ["peer", "group"].flatMap { route in
        ["stop", "rename"].flatMap { mutation in
            ["before-tool", "approval", "quota"].flatMap { stage in [false, true].map { (route, mutation, stage, $0) } }
        }
    })
    func delegatedWorkflowNotificationSettingsKeepParentLifetime(entry: String,
        scenario: (route: String, mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseWorkflowNotificationSettings(entry: entry, mutation: scenario.mutation,
            stage: scenario.stage, enabled: scenario.enabled, delegation: scenario.route)
    }

    @Test(arguments: [false, true], ["self", "peer", "group"].flatMap { route in
        ["stop", "rename"].flatMap { mutation in
            ["before-tool", "approval", "quota"].flatMap { stage in [false, true].map { (route, mutation, stage, $0) } }
        }
    })
    func laterWorkflowSettingsPreserveCompletedStep(manual: Bool,
        scenario: (route: String, mutation: String, stage: String, enabled: Bool)) async throws {
        try await exerciseWorkflowNotificationSettings(entry: manual ? "manual" : "schedule", mutation: scenario.mutation,
            stage: scenario.stage, enabled: scenario.enabled, delegation: scenario.route == "self" ? nil : scenario.route,
            laterStep: true)
    }

    private func exerciseWorkflowNotificationSettings(entry: String, mutation: String, stage: String,
                                                      enabled: Bool, delegation: String? = nil, laterStep: Bool = false) async throws {
        let revoked = mutation == "stop"
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-workflow-settings-\(UUID())")
        let barrier = AgentSettingsReservationBarrier(root: root), gate = WorkflowDirectGate()
        defer { barrier.open(); Task { await gate.release() }; try? FileManager.default.removeItem(at: root) }
        let eventKey = "connector:\(connector.uuidString.lowercased()):fixture"
        let trigger: AgentWorkflowTrigger = entry == "event" ? .event(eventKey) : entry == "schedule" ? .schedule("@hourly") : .manual
        let (_, model, workflow, id, _) = try await fixture(trigger: trigger, twoSteps: laterStep, peer: delegation != nil,
            addressedHistory: true, root: root, quotaFaultInjector: { try barrier.inject($0) })
        let ownerID = try #require(workflow.agentID)
        let targetID = try #require(delegation == nil ? ownerID : model.agents.first { $0.id != ownerID }?.id)
        var initial = try #require(model.agents.first { $0.id == targetID })
        initial.notifyOnAgentUpdates = !enabled
        #expect(await model.updateAgent(initial))
        if laterStep, targetID != ownerID {
            var parent = try #require(model.agents.first { $0.id == ownerID })
            parent.notifyOnAgentUpdates = !enabled
            #expect(await model.updateAgent(parent))
        }
        let peerChatID: UUID?, recipientID: UUID?
        if let delegation {
            peerChatID = try #require(await model.addConversation(agentID: targetID))
            if delegation == "group" {
                #expect(await model.createGroup(name: "Workflow delegated settings", summary: "", memberIDs: [ownerID, targetID]))
                recipientID = try #require(model.groups.first { $0.name == "Workflow delegated settings" }?.id)
            } else { recipientID = targetID }
        } else { peerChatID = nil; recipientID = nil }
        try await approve(model, workflow: workflow, id: id)
        var replaySourceID: UUID?
        if entry == "replay" {
            // Replay an actual completed run, then replay the first test run
            // for the fresh request. The runtime forbids replaying one ID twice.
            await model.runWorkflowNow(id: workflow.id)
            let seed = try #require(await model.workflowService?.runs(workflowID: workflow.id).first)
            expectNoDifference(seed.status, .succeeded)
            expectNoDifference(seed.origin, .manual)
            replaySourceID = seed.id
        }
        let profiles = try AgentService(storeURL: root.appending(path: "agents.json"))
        let originalOwner = await profiles.profile(id: ownerID)
        let probe = WorkflowSettingsProbe()
        await model.registry.register(WorkflowSettingsProvider(enabled: enabled, probe: probe,
            gate: stage == "before-tool" ? gate : nil, delegatedRecipientID: recipientID, laterStep: laterStep))
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let before = try #require(try await store.conversation(id: id))
        let unrelated = try await store.load().filter { $0.id != id && $0.id != peerChatID }
        let consent = model.workflowDirectBindings
        var oldApproval: PendingApproval?, runIDs: [UUID] = []
        var completedStepRows: [ChatMessage] = []
        for fresh in [false, true] {
            model.selection = id; model.route = .conversation(id)
            let replayID = replaySourceID
            let due = entry == "schedule" ? try #require(model.workflowNextRuns["@hourly"]) : base
            let work = Task {
                switch entry {
                case "event":
                    await model.dispatchWorkflowAuthenticatedEvent(.init(connectorID: connector, kind: "fixture",
                        externalEventID: fresh ? "settings-fresh" : "settings-original", payloadJSON: Data("{}".utf8), occurredAt: base))
                case "schedule": await model.runWorkflowScheduleTick(now: due)
                case "replay": await model.replayWorkflowRun(id: try #require(replayID))
                default: await model.runWorkflowNow(id: workflow.id)
                }
            }
            defer { work.cancel() }
            var previousApproval: PendingApproval?
            if laterStep {
                try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" } }
                let pending = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" })
                previousApproval = pending
                model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
            }
            var parentApproval: PendingApproval?
            if delegation != nil {
                try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "SendToAgent" } }
                let pending = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "SendToAgent" })
                parentApproval = pending
                model.handleTranscriptCardIntent(.approveReview(reviewID: pending.id))
            }
            var approval: PendingApproval?
            if !fresh, stage == "before-tool" {
                try await eventually { await gate.started }
                #expect(model.pendingAutoReviewApprovals.isEmpty)
            } else {
                try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" && $0.id != previousApproval?.id } }
                approval = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" && $0.id != previousApproval?.id })
            }
            let runID = try #require(await model.workflowService?.runs(workflowID: workflow.id).first { $0.status == .running }?.id)
            var assistantID = runID
            if laterStep {
                let chat = try #require(model.conversations.first { $0.id == id })
                let active = chat.messages.filter { message in
                    message.transcriptCards.contains { card in
                        guard card.id == message.id, card.lifecycle == .running else { return false }
                        if case .timeline = card.payload { return true }; return false
                    }
                }
                expectNoDifference(active.count, 1)
                assistantID = try #require(active.first?.id)
                #expect(assistantID != runID)
                let canonical = try #require(try await store.conversation(id: id))
                let firstStep = try #require(canonical.messages.first { $0.id == runID })
                expectNoDifference(firstStep.text, "WORKFLOW_SETTINGS_FIRST_STEP_RESULT")
                expectNoDifference(firstStep.deliveryStatus, .succeeded)
                let firstTimeline = try #require(firstStep.transcriptCards.first { $0.id == runID })
                expectNoDifference(firstTimeline.lifecycle, .succeeded)
                let previous = try #require(previousApproval)
                expectNoDifference(previous.fence.runID, runID)
                let firstReview = try #require(canonical.messages.first { $0.transcriptCards.contains {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == previous.id && $0.lifecycle == .approved }; return false
                } })
                completedStepRows += [firstStep, firstReview]
                if let approval { #expect(approval.id != previous.id) }
            }
            if let parentApproval { expectNoDifference(parentApproval.fence.runID, runID) }
            if let approval {
                expectNoDifference(approval.action.context.conversationID, id)
                if delegation == nil { expectNoDifference(approval.fence.runID, runID) }
                else { #expect(approval.fence.runID != runID) }
            }
            // Pending UI publication precedes its first SQL save. This matrix
            // checks retirement of durable cards, so establish that boundary
            // before Stop; it must not require a revoked scope to add a row.
            if stage == "approval" {
                let pendingCards = [parentApproval, approval].compactMap { $0 }
                try await eventually {
                    guard let canonical = try? await store.conversation(id: id) else { return false }
                    return pendingCards.allSatisfy { pending in
                        canonical.messages.flatMap(\.transcriptCards).contains {
                            if case .autoReview(let value) = $0.payload { return value.reviewID == pending.id }
                            return false
                        }
                    }
                }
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
                    barrier.arm(agentID: targetID)
                    model.handleTranscriptCardIntent(.approveReview(reviewID: current.id))
                    try await eventually { barrier.isWaiting }
                }
                if revoked { model.cancel() }
                else { model.renameConversation(id: id, title: "Rename during workflow settings") }
                await gate.release()
                if stage == "before-tool" {
                    if revoked {
                        try await eventually { await probe.results.count == 1 }
                        #expect(model.pendingAutoReviewApprovals.isEmpty)
                    } else {
                        try await eventually { model.pendingAutoReviewApprovals.contains { $0.action.context.metadata["tool"] == "update_state" && $0.id != previousApproval?.id } }
                        approval = try #require(model.pendingAutoReviewApprovals.first { $0.action.context.metadata["tool"] == "update_state" && $0.id != previousApproval?.id })
                    }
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
            try await work.value
            try await eventually { await probe.results.count == (fresh ? 2 : 1) }
            #expect(!model.isConversationWorking(id) && model.pendingAutoReviewApprovals.isEmpty)
            let results = await probe.results
            expectNoDifference(results, fresh ? [!revoked, true] : [!revoked])
            expectNoDifference(barrier.timedOut, false)
            let run = try #require(await model.workflowService?.runs(workflowID: workflow.id).first { $0.id == runID })
            runIDs.append(run.id); replaySourceID = run.id
            let expectedOrigin: AgentWorkflowRunOrigin
            switch entry {
            case "event": expectedOrigin = .trigger(eventKey)
            case "schedule": expectedOrigin = .trigger("schedule:@hourly")
            case "replay": expectedOrigin = .replay(try #require(replayID))
            default: expectedOrigin = .manual
            }
            expectNoDifference(run.origin, expectedOrigin)
            expectNoDifference(run.status, !fresh && revoked ? .cancelled : .succeeded)
            var saved = try #require(try await store.conversation(id: id))
            if !fresh, revoked, stage == "approval", let approval {
                let deadline = ContinuousClock.now + .seconds(2)
                while !saved.messages.flatMap(\.transcriptCards).contains(where: {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == approval.id && $0.lifecycle == .cancelled }; return false
                }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                    saved = try #require(try await store.conversation(id: id))
                }
            }
            expectNoDifference(saved.agentBinding, before.agentBinding)
            if !fresh, revoked {
                let anchor = try #require(saved.messages.first { $0.id == assistantID })
                let timeline = try #require(anchor.transcriptCards.first { $0.id == assistantID })
                expectNoDifference(timeline.lifecycle, .cancelled)
                if delegation == nil { expectNoDifference(anchor.deliveryStatus, .cancelled) }
                else { #expect([.succeeded, .cancelled].contains(anchor.deliveryStatus)) }
            }
            for pending in [parentApproval, approval].compactMap({ $0 }) {
                let card = try #require(saved.messages.flatMap(\.transcriptCards).first {
                    if case .autoReview(let value) = $0.payload { return value.reviewID == pending.id }; return false
                })
                expectNoDifference(card.lifecycle, !fresh && revoked && stage == "approval" && pending == approval ? .cancelled : .approved)
            }
            for message in completedStepRows { expectNoDifference(saved.messages.first { $0.id == message.id }, message) }
            for message in before.messages { expectNoDifference(saved.messages.first { $0.id == message.id }, message) }
            #expect(!saved.messages.contains { $0.role == .user && $0.text.contains("WORKFLOW_TASK_0") })
            let durable = try AgentService(storeURL: root.appending(path: "agents.json"))
            let target = try #require(await durable.profile(id: targetID))
            expectNoDifference(target.notifyOnAgentUpdates, !fresh && revoked ? !enabled : enabled)
            expectNoDifference(target.instructions, initial.instructions)
            if delegation != nil {
                let parent = await durable.profile(id: ownerID)
                expectNoDifference(parent, originalOwner)
            }
            let snapshot = await durable.currentSnapshot()
            expectNoDifference(snapshot.sidebarVisibility, [])
        }
        expectNoDifference(Set(runIDs).count, 2)
        let history = try #require(await model.workflowService?.runs(workflowID: workflow.id))
        expectNoDifference(history.count, entry == "replay" ? 3 : 2)
        expectNoDifference(model.workflowDirectBindings, consent)
        let requests = await probe.requests
        expectNoDifference(requests.count, 2)
        let priorSteps = await probe.priorSteps, priorStepResults = await probe.priorStepResults
        expectNoDifference(priorSteps.count, laterStep ? 2 : 0)
        expectNoDifference(priorStepResults, laterStep ? [true, true] : [])
        if delegation == nil {
            #expect(requests.allSatisfy { $0.conversationID == id && $0.messages.contains { $0.text.contains("WORKFLOW_REVIEWED_HISTORY") }
                && !$0.messages.contains { $0.text.contains("WORKFLOW_UNRELATED_SECRET") || $0.text.contains("WORKFLOW_PRIVATE_FACT") } })
        } else {
            #expect(requests.allSatisfy { !$0.messages.contains { $0.text.contains("WORKFLOW_REVIEWED_HISTORY") || $0.text.contains("WORKFLOW_UNRELATED_SECRET") || $0.text.contains("WORKFLOW_PRIVATE_FACT") || $0.text.contains("WORKFLOW_PEER_PRIVATE_FACT") } })
            if delegation == "group" { #expect(requests.allSatisfy { $0.conversationID == recipientID }) }
            #expect(model.runningGroups.isEmpty)
            let task = "Change your own notifications: DELEGATED_WORKFLOW_SETTINGS_TASK"
            if delegation == "group", let recipientID {
                expectNoDifference(model.groupMessages[recipientID, default: []].filter { $0.senderID == ownerID && $0.text == task }.count, 2)
            } else {
                expectNoDifference(model.agentMessages.filter { $0.senderID == ownerID && $0.recipientID == targetID && $0.text == task }.count, 2)
            }
        }
        for chat in unrelated {
            let saved = try await store.conversation(id: chat.id)
            expectNoDifference(saved, chat)
        }
        let ledger = try StorageQuotaLedger.live(dataRoot: root)
        let usage = await ledger.usage()
        expectNoDifference(usage.reservationCount, 0)
    }

    @Test func silenceAndTypedActionsNeverClaimUnperformedEffects() async throws {
        let (root, model, workflow, id, _) = try await fixture(silent: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await approve(model, workflow: workflow, id: id)
        await model.runWorkflowNow(id: workflow.id)
        expectNoDifference(model.workflowRuns.first?.status, .succeeded)
        expectNoDifference(model.workflowRuns.first?.outputs, [""])
        var changed = workflow; changed.steps += [.action(name: "notify", payload: "UNAUTHORIZED_NOTIFICATION")]
        #expect(await model.saveWorkflow(changed, replacingID: changed.id))
        try await approve(model, workflow: try #require(model.workflows.first { $0.id == workflow.id }), id: id)
        await model.runWorkflowNow(id: workflow.id)
        expectNoDifference(model.workflowRuns.first?.status, .failed)
        #expect(model.workflowRuns.first?.failure?.contains("was not authorized") == true)
        #expect(!model.conversations.flatMap(\.messages).contains { $0.text.contains("UNAUTHORIZED_NOTIFICATION") })
    }
}
