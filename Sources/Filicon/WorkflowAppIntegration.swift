import Foundation
import FiliconDomain
import FiliconProviderKit
import FiliconAgents
import FiliconAutomations
import FiliconAppServices

extension AppModel {
    func reloadWorkflows(executionLease: AgentWorkflowExecutionScope.Lease? = nil) async {
        if let executionLease, (try? executionLease.check()) == nil { return }
        guard let workflowService else {
            workflowError = "Workflow storage is unavailable."
            return
        }
        workflowIsLoading = true
        defer { workflowIsLoading = false }
        let snapshot: AgentWorkflowLibrarySnapshot
        do { snapshot = try await workflowService.verifiedSnapshot() }
        catch {
            if executionLease == nil || (try? executionLease?.check()) != nil {
                workflowLibraryRevision = nil
                workflowError = error.localizedDescription
            }
            return
        }
        workflowScheduleSequence &+= 1
        let scheduleSequence = workflowScheduleSequence
        var scheduleState: WorkflowScheduleTickResult?
        var scheduleError: String?
        do {
            scheduleState = try await workflowService.scheduleTick(at: .now, timeZone: workflowTimeZone,
                                                                    allowRun: false, executionLease: executionLease)
        } catch is CancellationError { }
        catch { scheduleError = error.localizedDescription }
        let runs = await workflowService.runs()
        let apply = {
            self.workflows = snapshot.workflows
            self.workflowLibraryRevision = snapshot.revision
            self.workflowRuns = runs
            if scheduleSequence >= self.workflowScheduleAppliedSequence {
                self.workflowScheduleAppliedSequence = scheduleSequence
                self.workflowNextRuns = scheduleState?.nextRuns ?? [:]
                self.workflowError = scheduleError ?? scheduleState?.errors.first
            }
        }
        if let executionLease { try? executionLease.commit(apply) }
        else { apply() }
        await reloadWorkflowDirectSessions(executionLease: executionLease)
    }

    func saveWorkflow(_ proposed: AgentWorkflow, replacingID: String? = nil, expectedRevision: UUID? = nil) async -> Bool {
        guard let workflowService else { workflowError = "Workflow storage is unavailable."; return false }
        do {
            if let replacingID { invalidateWorkflowDirectExecutions(workflowID: replacingID) }
            if let replacingID { _ = try await workflowService.update(id: replacingID, with: proposed, expectedRevision: expectedRevision) }
            else { _ = try await workflowService.create(proposed) }
            await reloadWorkflows()
            return true
        } catch {
            if case AgentWorkflowError.concurrentUpdate = error { await reloadWorkflows() }
            workflowError = error.localizedDescription
            return false
        }
    }

    func setWorkflowEnabled(id: String, enabled: Bool, expectedRevision: UUID? = nil) async {
        guard let workflowService else { return }
        invalidateWorkflowDirectExecutions(workflowID: id)
        do { _ = try await workflowService.setEnabled(enabled, id: id, expectedRevision: expectedRevision); await reloadWorkflows() }
        catch {
            if case AgentWorkflowError.concurrentUpdate = error { await reloadWorkflows() }
            workflowError = error.localizedDescription
        }
    }

    func deleteWorkflow(id: String, expectedRevision: UUID? = nil) async {
        guard let workflowService else { return }
        invalidateWorkflowDirectExecutions(workflowID: id)
        do { try await workflowService.delete(id: id, expectedRevision: expectedRevision); await reloadWorkflows() }
        catch {
            if case AgentWorkflowError.concurrentUpdate = error { await reloadWorkflows() }
            workflowError = error.localizedDescription
        }
    }

    func runWorkflowNow(id: String) async {
        guard let workflowService, let lease = try? workflowExecutionScope.capture() else { return }
        do {
            _ = try await workflowService.runNow(id: id, executionLease: lease)
            try lease.check(); await reloadWorkflows(executionLease: lease)
        } catch is CancellationError { }
        catch { if (try? lease.check()) != nil { workflowError = error.localizedDescription } }
    }

    func cancelWorkflow(id: String) async {
        invalidateWorkflowDirectExecutions(workflowID: id)
        await workflowService?.cancel(workflowID: id)
        await reloadWorkflows()
    }

    func cancelWorkflowRun(id: UUID) async {
        cancelWorkflowDirectRun(id)
        await workflowService?.cancel(runID: id)
        await reloadWorkflows()
    }

    func replayWorkflowRun(id: UUID) async {
        guard let workflowService, let lease = try? workflowExecutionScope.capture() else { return }
        do {
            _ = try await workflowService.replay(runID: id, executionLease: lease)
            try lease.check(); await reloadWorkflows(executionLease: lease)
        } catch is CancellationError { }
        catch { if (try? lease.check()) != nil { workflowError = error.localizedDescription } }
    }

    func importWorkflowText(_ markdown: String, fallbackName: String? = nil) async -> Bool {
        guard let workflowService else { return false }
        do { _ = try await workflowService.importText(markdown, fallbackName: fallbackName); await reloadWorkflows(); return true }
        catch { workflowError = error.localizedDescription; return false }
    }

    func importWorkflowFile(_ url: URL) async -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AgentWorkflowError.persistenceUnsafe }
            guard (values.fileSize ?? 0) <= AgentWorkflowLimits.maximumBodyBytes + 8_192 else {
                throw AgentWorkflowError.boundsExceeded("SKILL.md")
            }
            return await importWorkflowText(try String(contentsOf: url, encoding: .utf8), fallbackName: url.deletingPathExtension().lastPathComponent)
        } catch { workflowError = error.localizedDescription; return false }
    }

    func importWorkflowURL(_ rawValue: String) async -> Bool {
        guard let url = URL(string: rawValue.trimmingCharacters(in: .whitespacesAndNewlines)), let workflowService else {
            workflowError = AgentWorkflowError.insecureURL.localizedDescription
            return false
        }
        do { _ = try await workflowService.linkLiveSource(url); await reloadWorkflows(); return true }
        catch { workflowError = error.localizedDescription; return false }
    }

    func importPrivateSkillsAsWorkflows() async {
        guard let workflowService else { return }
        let records = Array(privateSkills.prefix(AgentWorkflowLimits.maximumWorkflows))
        var payloads: [AgentWorkflowSkillImportPayload] = []
        for record in records {
            do {
                let document = try await privateSkillLibrary.read(id: record.id)
                payloads.append(.init(
                    identifier: document.record.id,
                    name: document.record.name,
                    description: document.record.description,
                    skillMarkdown: document.body,
                    sourceReference: "private-skill:\(document.record.id)"
                ))
            } catch { workflowError = error.localizedDescription }
        }
        let result = await workflowService.portPrivateSkills(payloads)
        await reloadWorkflows()
        if !result.skipped.isEmpty { workflowError = result.skipped.map(\.reason).joined(separator: "\n") }
    }

    func setWorkflowRuntimeActive(_ active: Bool) {
        if active { startWorkflowScheduleCoordinator() }
        else { workflowScheduleTask?.cancel(); workflowScheduleTask = nil }
    }

    func runWorkflowScheduleTick(now: Date = .now) async {
        guard let workflowService, let lease = try? workflowExecutionScope.capture() else { return }
        workflowScheduleSequence &+= 1
        let sequence = workflowScheduleSequence
        do {
            let result = try await workflowService.scheduleTick(at: now, timeZone: workflowTimeZone, executionLease: lease)
            let runs = await workflowService.runs()
            try lease.commit {
                if sequence >= workflowScheduleAppliedSequence {
                    workflowScheduleAppliedSequence = sequence
                    workflowNextRuns = result.nextRuns
                    if let error = result.errors.first { workflowError = error }
                }
                workflowRuns = runs
            }
        } catch is CancellationError { }
        catch {
            if (try? lease.check()) != nil, sequence >= workflowScheduleAppliedSequence {
                workflowScheduleAppliedSequence = sequence
                workflowError = error.localizedDescription
            }
        }
    }

    private var workflowTimeZone: TimeZone {
        settings.timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .current
    }

    func startWorkflowScheduleCoordinator() {
        guard workflowScheduleTask == nil else { return }
        workflowScheduleTask = Task { [weak self] in
            await WorkflowSchedulePump.run(tick: { [weak self] in
                await self?.runWorkflowScheduleTick()
                await self?.reconcileAbandonedWorkflowEvents()
            }, wait: { try await Task.sleep(for: .seconds(30)) })
        }
    }
}

/// The clock remains independent of in-flight runs. Structured children are
/// cancelled when the coordinator stops; completed children are drained.
enum WorkflowSchedulePump {
    private enum Event: Sendable { case tickCompleted, wake, stopped }

    static func run(tick: @escaping @Sendable () async -> Void,
                    wait: @escaping @Sendable () async throws -> Void) async {
        await withTaskGroup(of: Event.self) { group in
            var active = 1
            group.addTask { await tick(); return .tickCompleted }
            group.addTask { do { try await wait(); return .wake } catch { return .stopped } }
            while let event = await group.next() {
                if Task.isCancelled { break }
                switch event {
                case .tickCompleted: active -= 1
                case .wake:
                    if active < AgentWorkflowLimits.maximumWorkflows + 1 {
                        active += 1
                        group.addTask { await tick(); return .tickCompleted }
                    }
                    group.addTask { do { try await wait(); return .wake } catch { return .stopped } }
                case .stopped:
                    group.cancelAll()
                    return
                }
            }
            group.cancelAll()
        }
    }
}

struct AppWorkflowPromptExecutor: AgentWorkflowPromptExecuting {
    let registry: ProviderRegistry
    let agents: AgentService
    let scheduler: AgentExecutionScheduler
    let sharedSession: (@Sendable (AgentWorkflowPromptRequest) async throws -> String?)?

    init(registry: ProviderRegistry, agents: AgentService, scheduler: AgentExecutionScheduler = AgentExecutionScheduler(),
         sharedSession: (@Sendable (AgentWorkflowPromptRequest) async throws -> String?)? = nil) {
        self.registry = registry; self.agents = agents; self.scheduler = scheduler
        self.sharedSession = sharedSession
    }

    func executePrompt(_ request: AgentWorkflowPromptRequest) async throws -> String {
        try Task.checkCancellation()
        try request.executionLease?.check()
        // The shared runner owns the agent lane. Acquiring it here first
        // would deadlock. Only absence of a host grant permits text-only use.
        if let sharedSession, let output = try await sharedSession(request) { return output }
        try Task.checkCancellation(); try request.executionLease?.check()
        guard let agentID = request.agentID else {
            throw ProviderError.transport("The workflow's selected agent or provider is unavailable.")
        }
        return try await scheduler.withExclusiveAccess(agentID: agentID) {
            try await executeExclusive(request)
        }
    }

    private func executeExclusive(_ request: AgentWorkflowPromptRequest) async throws -> String {
        try Task.checkCancellation()
        try request.executionLease?.check()
        guard let agentID = request.agentID,
              let profile = await agents.profile(id: agentID), profile.archivedAt == nil,
              let provider = await registry.provider(id: profile.providerID) else {
            throw ProviderError.transport("The workflow's selected agent or provider is unavailable.")
        }
        try Task.checkCancellation()
        try request.executionLease?.check()
        var userText = request.prompt
        if !request.priorOutputs.isEmpty {
            userText += "\n\nPrior workflow outputs:\n" + request.priorOutputs.joined(separator: "\n")
        }
        userText = Self.boundedUTF8(userText, maximumBytes: AgentWorkflowLimits.maximumBodyBytes)
        let messages = [
            ChatMessage(role: .system, text: profile.instructions),
            ChatMessage(role: .user, text: userText),
        ]
        let inference = InferenceRequest(conversationID: request.runID, modelID: profile.modelID, messages: messages)
        let result = try await TextOnlyInference.collect(provider.stream(inference),
            maximumOutputBytes: AgentWorkflowLimits.maximumBodyBytes) {
            try request.executionLease?.check()
        }
        return result.text
    }

    private static func boundedUTF8(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var end = value.utf8.index(value.utf8.startIndex, offsetBy: maximumBytes)
        while end > value.utf8.startIndex,
              end < value.utf8.endIndex,
              value.utf8[end] & 0b1100_0000 == 0b1000_0000 {
            end = value.utf8.index(before: end)
        }
        return String(decoding: value.utf8[..<end], as: UTF8.self)
    }
}
