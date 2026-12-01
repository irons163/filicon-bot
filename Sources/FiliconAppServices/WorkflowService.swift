import Foundation
import FiliconAccount
import CryptoKit
import FiliconAgents
import FiliconAutomations

public struct WorkflowScheduleTickResult: Sendable {
    public let nextRuns: [String: Date]
    public let runs: [AgentWorkflowRun]
    public let errors: [String]
}

private struct ScheduledWorkflowOutcome: Sendable {
    let workflowID: String
    let expression: String
    let next: Date?
    let run: AgentWorkflowRun?
    let error: String?
}

/// App-facing boundary for workflow CRUD, import, dispatch, cancellation, and durable history.
/// Event listeners and schedulers supply already-authenticated/validated keys; this coordinator
/// only dispatches exact trigger matches and never grants connector or tool authority.
public actor WorkflowService {
    private struct EventKey: Encodable { let connector: UUID; let externalID: String }
    private struct EventContent: Encodable { let kind: String; let payload: Data }
    private let store: AgentWorkflowStore
    private let runtime: AgentWorkflowRuntime
    private let executionScope: AgentWorkflowExecutionScope
    private let recoverWebhookEvents: Bool

    public init(store: AgentWorkflowStore, runtime: AgentWorkflowRuntime,
                executionScope: AgentWorkflowExecutionScope = .init(), recoverWebhookEvents: Bool = false) {
        self.store = store
        self.runtime = runtime
        self.executionScope = executionScope
        self.recoverWebhookEvents = recoverWebhookEvents
    }

    public static func persistent(workflowsURL: URL, runHistoryURL: URL,
                                  promptExecutor: any AgentWorkflowPromptExecuting,
                                  actionAuthorizer: any AgentWorkflowActionAuthorizing = DenyAllAgentWorkflowActions(),
                                  actionHandler: any AgentWorkflowActionHandling,
                                  defaultDeadline: TimeInterval = 15 * 60,
                                  executionScope: AgentWorkflowExecutionScope = .init(),
                                  recoverWebhookEvents: Bool = false) throws -> WorkflowService {
        let executor = AuthorizedAgentWorkflowExecutor(
            promptExecutor: promptExecutor,
            actionAuthorizer: actionAuthorizer,
            actionHandler: actionHandler
        )
        return try WorkflowService(
            store: AgentWorkflowStore(persistenceURL: workflowsURL),
            runtime: AgentWorkflowRuntime(
                executor: executor,
                defaultDeadline: defaultDeadline,
                historyURL: runHistoryURL,
                executionScope: executionScope,
                preserveRecoverableEvents: recoverWebhookEvents,
                requireRecoveryAccountRevision: recoverWebhookEvents
            ),
            executionScope: executionScope,
            recoverWebhookEvents: recoverWebhookEvents
        )
    }

    public func workflows() async -> [AgentWorkflow] { await store.list() }
    public func workflow(id: String) async -> AgentWorkflow? { await store.get(id) }
    public func writeSnapshot() async -> AgentWorkflowLibrarySnapshot { await store.writeSnapshot() }
    public func verifiedSnapshot() async throws -> AgentWorkflowLibrarySnapshot { try await store.verifiedSnapshot() }
    public func applyAgentWrite(_ change: AgentWorkflowWrite, lifetime: AgentWorkflowWriteLifetime,
                                at date: Date = .now) async throws -> AgentWorkflow {
        let before = await store.list()
        let saved = try await store.applyAgentWrite(change, lifetime: lifetime, at: date)
        if let previous = change.previous { await cancelAffectedRuns(id: previous.id, library: before) }
        return saved
    }
    public func applyAgentDeletion(_ change: AgentWorkflowDeletion, lifetime: AgentWorkflowDeletionLifetime) async throws {
        let before = await store.list()
        try await store.applyAgentDeletion(change, lifetime: lifetime)
        await cancelAffectedRuns(id: change.workflow.id, library: before)
    }
    public func runs(workflowID: String? = nil) async -> [AgentWorkflowRun] {
        await runtime.runs(workflowID: workflowID)
    }

    @discardableResult
    public func create(_ workflow: AgentWorkflow) async throws -> AgentWorkflow {
        try await store.create(workflow)
    }

    @discardableResult
    public func update(id: String, with workflow: AgentWorkflow, expectedRevision: UUID? = nil) async throws -> AgentWorkflow {
        let before = await store.list()
        let saved = try await store.update(id, with: workflow, expectedRevision: expectedRevision)
        await cancelAffectedRuns(id: id, library: before)
        return saved
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool, id: String, expectedRevision: UUID? = nil) async throws -> AgentWorkflow {
        let before = await store.list()
        let saved = try await store.setEnabled(enabled, id: id, expectedRevision: expectedRevision)
        await cancelAffectedRuns(id: id, library: before)
        return saved
    }

    public func delete(id: String, expectedRevision: UUID? = nil) async throws {
        let before = await store.list()
        try await store.delete(id, expectedRevision: expectedRevision)
        await cancelAffectedRuns(id: id, library: before)
    }

    private func cancelAffectedRuns(id: String, library: [AgentWorkflow]) async {
        let byID = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        for workflow in library {
            var visited = Set<String>(), pending = [workflow.id]
            while let next = pending.popLast() {
                guard visited.insert(next).inserted else { continue }
                if next == id { await runtime.cancel(workflowID: workflow.id); break }
                if let value = byID[next] { pending += AgentWorkflowReferenceResolver.mentionedIDs(in: value, library: library) }
            }
        }
    }

    @discardableResult
    public func importText(_ markdown: String, fallbackName: String? = nil) async throws -> AgentWorkflow {
        try await store.importText(markdown, fallbackName: fallbackName)
    }

    @discardableResult
    public func importSkill(_ payload: AgentWorkflowSkillImportPayload) async throws -> AgentWorkflow {
        try await store.importSkill(payload)
    }

    @discardableResult
    public func importURL(_ url: URL, fallbackName: String? = nil,
                          fetcher: any AgentWorkflowHTTPSFetching = URLSessionAgentWorkflowFetcher()) async throws -> AgentWorkflow {
        try await store.importURL(url, fallbackName: fallbackName, fetcher: fetcher)
    }

    @discardableResult
    public func linkLiveSource(_ url: URL, fallbackName: String? = nil) async throws -> AgentWorkflow {
        try await store.linkLiveSource(url, fallbackName: fallbackName)
    }

    public func portPrivateSkills(_ payloads: [AgentWorkflowSkillImportPayload]) async -> AgentWorkflowImportResult {
        await store.portPrivateSkills(payloads)
    }

    /// Ensures the managed workflow used by Teach recordings exists without
    /// replacing a user's already-installed implementation.
    @discardableResult
    public func ensureLearningWorkflow(agentID: UUID?) async throws -> AgentWorkflow {
        if var existing = try await store.verifiedSnapshot().workflows.first(where: { $0.id == "learn-from-demonstration" }) {
            if !existing.isEnabled {
                existing = try await setEnabled(true, id: existing.id)
            }
            return existing
        }
        return try await store.create(.init(
            id: "learn-from-demonstration",
            agentID: agentID,
            name: "Learn from demonstration",
            description: "Analyze a private Teach recording and turn the demonstrated task into reusable instructions.",
            steps: [.prompt("Analyze the attached Teach recording carefully. Infer the demonstrated task, important decisions, and repeatable steps. Produce concise reusable instructions, call out uncertainty, and never invent actions that are not visible in the recording.")]
        ))
    }

    public func runNow(id: String, deadline: TimeInterval? = nil,
                       executionLease: AgentWorkflowExecutionScope.Lease? = nil) async throws -> AgentWorkflowRun {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        let snapshot = try await store.verifiedSnapshot()
        let library = snapshot.workflows
        try lease.check()
        guard let workflow = library.first(where: { $0.id == id }) else { throw AgentWorkflowError.notFound }
        return await runtime.runManual(workflow, library: library, deadline: deadline, executionLease: lease, definitionLease: snapshot.definitionLease)
    }

    public func dispatchEvent(_ event: String, deadline: TimeInterval? = nil,
                              executionLease: AgentWorkflowExecutionScope.Lease? = nil) async throws -> [AgentWorkflowRun] {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        let normalized = try Self.normalized(event, maximumCharacters: 128, field: "event")
        let snapshot = try await store.verifiedSnapshot()
        let library = snapshot.workflows
        try lease.check()
        return await runtime.fire(event: normalized, workflows: library, deadline: deadline, executionLease: lease, definitionLease: snapshot.definitionLease)
    }

    /// Handoff of an authenticated delivery. The durable receipt is written
    /// before this returns; payload bytes are hashed and are not stored here.
    public func hasVerifiedEvent(_ event: AutomationEvent, accountID: String,
                                 executionLease: AgentWorkflowExecutionScope.Lease) async throws -> Bool {
        let identity = try Self.eventIdentity(event, accountID: accountID)
        let lease = try executionScope.capture(inheriting: executionLease)
        return try await runtime.hasVerifiedEvent(key: identity.key, contentDigest: identity.content,
                                                  accountID: accountID, trigger: identity.trigger, executionLease: lease)
    }

    /// Reconcile all abandoned webhook receipts after the active account has
    /// been restored. A receipt for a retired workspace account cannot hold
    /// the shared workflow queue open for newer valid deliveries.
    public func recoverVerifiedWebhookRuns(
        accountID: String, agents: AgentService, sessions: WorkflowDirectSessionBindingStore,
        ingress: AutomationIngressAuthority, executionLease: AgentWorkflowExecutionScope.Lease,
        restoreAccount: @Sendable () async throws -> (revision: UUID, fence: AgentWorkflowEventCommitFence)?,
        restoreTeams: @Sendable () async throws -> MicrosoftTeamsIdentityLease? = { nil }
    ) async throws -> Bool {
        guard recoverWebhookEvents else { return false }
        let lease = try executionScope.capture(inheriting: executionLease)
        let candidates = try await runtime.recoverableEvents(accountID: nil, executionLease: lease)
        guard !candidates.isEmpty, let account = try await restoreAccount() else { return false }
        var firstError: (any Error)?
        var didChange = false
        for candidate in candidates {
            try lease.check()
            try account.fence.commit {}
            do {
                let changed = try await recoverWebhookRun(candidate, accountID: accountID, accountRevision: account.revision,
                    accountFence: account.fence, agents: agents, sessions: sessions, ingress: ingress, lease: lease,
                    restoreTeams: restoreTeams)
                didChange = didChange || changed
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return didChange
    }

    private func recoverWebhookRun(
        _ candidate: AgentWorkflowEventRecoveryCandidate, accountID: String, accountRevision: UUID,
        accountFence: AgentWorkflowEventCommitFence, agents: AgentService, sessions: WorkflowDirectSessionBindingStore,
        ingress: AutomationIngressAuthority, lease: AgentWorkflowExecutionScope.Lease,
        restoreTeams: @Sendable () async throws -> MicrosoftTeamsIdentityLease?
    ) async throws -> Bool {
        func retire(_ ids: Set<UUID>) async throws -> Bool {
            try await runtime.retireRecoverableTargets(candidate, runIDs: ids, accountID: candidate.accountID,
                                                       executionLease: lease, accountFence: accountFence)
        }
        let all = Set(candidate.targets.map(\.runID))
        guard candidate.accountID == accountID, candidate.metadata.accountRevision == accountRevision else {
            return try await retire(all)
        }
        let source: AutomationIngressRecoveryIdentity
        do { source = try JSONDecoder().decode(AutomationIngressRecoveryIdentity.self, from: candidate.metadata.source) }
        catch is DecodingError { return try await retire(all) }

        let teamsLease: MicrosoftTeamsIdentityLease?
        if source.requiresTeamsIdentity {
            guard let restored = try await restoreTeams() else { return try await retire(all) }
            teamsLease = restored
        } else { teamsLease = nil }
        let routeFence = AgentWorkflowEventCommitFence { operation in
            try ingress.commitRecoveredRoute(source, trustedReceiptKey: candidate.key,
                                             trustedReceiptContent: candidate.contentDigest,
                                             accountID: accountID, teamsLease: teamsLease,
                                             operation: operation)
        }
        do { try routeFence.commit {} }
        catch AutomationIngressError.invalidRoute { return try await retire(all) }
        catch is MicrosoftTeamsIdentityError { return try await retire(all) }
        catch is CancellationError {
            try lease.check()
            return try await retire(all)
        }

        let snapshot: AgentWorkflowLibrarySnapshot
        do { snapshot = try await store.restoreDefinitionRecoveryIdentity(candidate.metadata.definition) }
        catch AgentWorkflowError.concurrentUpdate { return try await retire(all) }
        guard let definition = snapshot.definitionLease else { throw AgentWorkflowError.persistenceUnsafe }
        var targets: [AgentWorkflowVerifiedEventTarget] = []
        var revoked = Set<UUID>()
        for pending in candidate.targets {
            guard let workflow = snapshot.workflows.first(where: { $0.id == pending.workflowID }),
                  workflow.isEnabled, workflow.trigger == .event(candidate.trigger),
                  workflow.agentID == pending.recoveryPersona?.agentID, let sessionIdentity = pending.recoverySession else {
                revoked.insert(pending.runID)
                continue
            }
            do {
                let targetLease: AgentWorkflowExecutionScope.Lease
                if let persona = pending.recoveryPersona {
                    targetLease = try await agents.restoreQueuedRecoveryIdentity(persona)
                } else { targetLease = lease }
                try sessions.commitRecoveryIdentities([sessionIdentity]) {}
                targets.append(.init(workflow: workflow, lease: targetLease,
                    session: pending.bindingID.map(AgentWorkflowEventSession.binding) ?? .none,
                    recoveryPersona: pending.recoveryPersona, recoverySession: sessionIdentity))
            } catch is CancellationError {
                try lease.check()
                revoked.insert(pending.runID)
            } catch WorkflowDirectSessionError.reviewRequired {
                revoked.insert(pending.runID)
            }
        }
        if !revoked.isEmpty { return try await retire(revoked) }

        let sourceFence = accountFence.followed(by: .init { operation in
            do { try routeFence.commit(operation) }
            catch AutomationIngressError.invalidRoute { throw CancellationError() }
            catch is MicrosoftTeamsIdentityError { throw CancellationError() }
        })
        return try await runtime.adoptRecoverableEvent(candidate, accountID: accountID, targets: targets,
            library: snapshot.workflows, executionLease: lease, definitionLease: definition, sourceFence: sourceFence,
            accountRevision: accountRevision, commitSessions: { identities, operation in
                do { try sessions.commitRecoveryIdentities(identities, operation: operation) }
                catch WorkflowDirectSessionError.reviewRequired { throw CancellationError() }
            })
    }

    @discardableResult
    public func enqueueVerifiedEvent(_ event: AutomationEvent, accountID: String, snapshot: AgentWorkflowLibrarySnapshot,
                                     targets: [AgentWorkflowVerifiedEventTarget],
                                     executionLease: AgentWorkflowExecutionScope.Lease,
                                     sourceFence: AgentWorkflowEventCommitFence? = nil,
                                     executionFence: AgentWorkflowEventCommitFence? = nil,
                                     recoverySource: Data? = nil, recoveryAccountRevision: UUID? = nil) async throws -> Bool {
        let identity = try Self.eventIdentity(event, accountID: accountID)
        guard let definitionLease = snapshot.definitionLease else { throw AgentWorkflowError.persistenceUnsafe }
        let expected = snapshot.workflows.filter { $0.isEnabled && $0.trigger == .event(identity.trigger) }
        guard Set(targets.map(\.workflow)) == Set(expected), targets.count == expected.count else {
            throw AgentWorkflowError.triggerMismatch
        }
        let lease = try executionScope.capture(inheriting: executionLease)
        return try await runtime.enqueueVerifiedEvent(key: identity.key, contentDigest: identity.content, accountID: accountID,
            trigger: identity.trigger, targets: targets, library: snapshot.workflows, executionLease: lease,
            definitionLease: definitionLease, sourceFence: sourceFence, executionFence: executionFence,
            recoverySource: recoverySource, recoveryAccountRevision: recoveryAccountRevision)
    }

    private static func eventIdentity(_ event: AutomationEvent, accountID: String) throws -> (key: String, content: String, trigger: String) {
        guard !event.externalEventID.isEmpty, event.externalEventID.utf8.count <= 4_096,
              event.payloadJSON.count <= 10_485_760, !accountID.isEmpty, accountID.utf8.count <= 1_024,
              event.occurredAt.timeIntervalSince1970.isFinite else { throw AgentWorkflowError.malformed("workflow event") }
        let kind = event.kind.trimmingCharacters(in: .whitespacesAndNewlines)
        let trigger = "connector:\(event.connectorID.uuidString.lowercased()):\(kind)"
        guard !kind.isEmpty, trigger.count <= 128 else { throw AgentWorkflowError.malformed("workflow event") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        func digest<T: Encodable>(_ value: T) throws -> String {
            SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
        }
        let key = try digest(EventKey(connector: event.connectorID, externalID: event.externalEventID))
        let content = try digest(EventContent(kind: event.kind, payload: event.payloadJSON))
        return (key, content, trigger)
    }

    /// Called when the scheduler declares one normalized schedule expression due.
    public func dispatchSchedule(_ schedule: String, deadline: TimeInterval? = nil,
                                 executionLease: AgentWorkflowExecutionScope.Lease? = nil) async throws -> [AgentWorkflowRun] {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        let normalized = try Self.normalizedSchedule(schedule)
        let snapshot = try await store.verifiedSnapshot()
        let library = snapshot.workflows
        try lease.check()
        return await runtime.fire(schedule: normalized, workflows: library, deadline: deadline, executionLease: lease, definitionLease: snapshot.definitionLease)
    }

    /// The same durable cursor and run admission are shared by all instances.
    /// At most one missed occurrence is admitted on return from sleep/restart.
    public func scheduleTick(at now: Date, timeZone: TimeZone, allowRun: Bool = true,
                             executionLease: AgentWorkflowExecutionScope.Lease? = nil) async throws -> WorkflowScheduleTickResult {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        let snapshot = try await store.verifiedSnapshot()
        let scheduled = snapshot.workflows.filter { workflow in
            if case .schedule = workflow.trigger { return workflow.isEnabled }
            return false
        }
        try await runtime.retainScheduledWorkflows(Set(scheduled.map(\.id)), executionLease: lease,
                                                   definitionLease: snapshot.definitionLease)
        let runtime = self.runtime
        let outcomes = try await withThrowingTaskGroup(of: ScheduledWorkflowOutcome.self) { group in
            for workflow in scheduled {
                guard case .schedule(let expression) = workflow.trigger else { continue }
                group.addTask {
                    do {
                        try lease.check()
                        let candidate = try AutomationSchedule.nextRun(for: expression, after: now, defaultTimeZone: timeZone)
                        let result = try await runtime.scheduledTick(workflow, library: snapshot.workflows, now: now,
                            nextAfterNow: candidate, timeZoneIdentifier: timeZone.identifier, allowRun: allowRun,
                            scheduleRevision: snapshot.scheduleRevisions[workflow.id],
                            executionLease: lease, definitionLease: snapshot.definitionLease)
                        return .init(workflowID: workflow.id, expression: expression, next: result.next, run: result.run, error: nil)
                    } catch is CancellationError { throw CancellationError() }
                    catch { return .init(workflowID: workflow.id, expression: expression, next: nil, run: nil,
                                         error: "\(workflow.name): \(error.localizedDescription)") }
                }
            }
            var results: [ScheduledWorkflowOutcome] = []
            for try await outcome in group { results.append(outcome) }
            return results.sorted { $0.workflowID < $1.workflowID }
        }
        var next: [String: Date] = [:], records: [AgentWorkflowRun] = [], errors: [String] = []
        for outcome in outcomes {
            if let value = outcome.next { next[outcome.expression] = min(next[outcome.expression] ?? value, value) }
            if let run = outcome.run { records.append(run) }
            if let error = outcome.error { errors.append(error) }
        }
        try lease.check()
        return .init(nextRuns: next, runs: records, errors: errors)
    }

    public func replay(runID: UUID, deadline: TimeInterval? = nil,
                       executionLease: AgentWorkflowExecutionScope.Lease? = nil) async throws -> AgentWorkflowRun {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        let snapshot = try await store.verifiedSnapshot()
        let library = snapshot.workflows
        guard let prior = await runtime.runs().first(where: { $0.id == runID }),
              let workflow = library.first(where: { $0.id == prior.workflowID }) else {
            throw AgentWorkflowError.replayRejected
        }
        try lease.check()
        return try await runtime.replay(runID: runID, workflow: workflow, library: library, deadline: deadline, executionLease: lease, definitionLease: snapshot.definitionLease)
    }

    public func cancel(workflowID: String) async { await runtime.cancel(workflowID: workflowID) }
    public func cancel(runID: UUID) async { await runtime.cancel(runID: runID) }

    public func cancelAll() async {
        executionScope.invalidate()
        await runtime.cancelAll()
    }

    private static func normalized(_ value: String, maximumCharacters: Int, field: String) throws -> String {
        let clean = value
            .replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AgentWorkflowError.malformed("empty \(field)") }
        guard clean.count <= maximumCharacters else { throw AgentWorkflowError.boundsExceeded(field) }
        return clean
    }

    private static func normalizedSchedule(_ value: String) throws -> String {
        let clean = try normalized(value, maximumCharacters: 256, field: "schedule")
        return clean.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
    }
}
