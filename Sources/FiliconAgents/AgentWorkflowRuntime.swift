import Foundation

public enum AgentWorkflowEventSession: Hashable, Sendable {
    case none
    case binding(UUID)
}

/// Comparison data only; recovery still requires account, source, definition
/// and persona fences. No conversation contents or private prompts are stored.
public struct WorkflowSessionRecoveryIdentity: Codable, Equatable, Sendable {
    private let version: UInt8
    public let workflowID: String
    public let bindingID: UUID?
    public let revision: UUID
    public var isSupported: Bool { version == 1 }

    public init(workflowID: String, bindingID: UUID?, revision: UUID) {
        version = 1; self.workflowID = workflowID; self.bindingID = bindingID; self.revision = revision
    }
}

public struct AgentWorkflowEventCommitFence: Sendable {
    private let guardCommit: @Sendable (_ operation: () throws -> Void) throws -> Void
    public init(_ guardCommit: @escaping @Sendable (_ operation: () throws -> Void) throws -> Void) {
        self.guardCommit = guardCommit
    }
    public func commit(_ operation: () throws -> Void) throws { try guardCommit(operation) }

    public func followed(by inner: Self?) -> Self {
        guard let inner else { return self }
        return Self { operation in try commit { try inner.commit(operation) } }
    }
}

public struct AgentWorkflowVerifiedEventTarget: Sendable {
    public let workflow: AgentWorkflow
    public let lease: AgentWorkflowExecutionScope.Lease
    public let session: AgentWorkflowEventSession
    public let agentUnavailable: Bool
    public let recoveryPersona: QueuedAgentRecoveryIdentity?
    public let recoverySession: WorkflowSessionRecoveryIdentity?
    public let sessionFence: AgentWorkflowEventCommitFence?
    public init(workflow: AgentWorkflow, lease: AgentWorkflowExecutionScope.Lease, session: AgentWorkflowEventSession,
                agentUnavailable: Bool = false, recoveryPersona: QueuedAgentRecoveryIdentity? = nil,
                recoverySession: WorkflowSessionRecoveryIdentity? = nil, sessionFence: AgentWorkflowEventCommitFence? = nil) {
        self.workflow = workflow; self.lease = lease; self.session = session; self.agentUnavailable = agentUnavailable
        self.recoveryPersona = recoveryPersona
        self.recoverySession = recoverySession; self.sessionFence = sessionFence
    }
}

public struct AgentWorkflowStepRequest: Hashable, Sendable {
    public var workflowID: String
    public var agentID: UUID?
    public var runID: UUID
    public var generation: UInt64
    public var stepIndex: Int
    public var step: AgentWorkflowStep
    public var referencedWorkflows: [AgentWorkflow]
    public var priorOutputs: [String]
    public var executionLease: AgentWorkflowExecutionScope.Lease?
    public var definitionLease: AgentWorkflowDefinitionLease?
    public var workflow: AgentWorkflow?
    public var origin: AgentWorkflowRunOrigin
    public var eventSession: AgentWorkflowEventSession?
    public init(workflowID: String, agentID: UUID? = nil, runID: UUID, generation: UInt64, stepIndex: Int,
                step: AgentWorkflowStep, referencedWorkflows: [AgentWorkflow], priorOutputs: [String],
                executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                workflow: AgentWorkflow? = nil, origin: AgentWorkflowRunOrigin = .manual,
                definitionLease: AgentWorkflowDefinitionLease? = nil, eventSession: AgentWorkflowEventSession? = nil) {
        self.workflowID = workflowID; self.agentID = agentID; self.runID = runID; self.generation = generation; self.stepIndex = stepIndex
        self.step = step; self.referencedWorkflows = referencedWorkflows; self.priorOutputs = priorOutputs
        self.executionLease = executionLease; self.definitionLease = definitionLease
        self.workflow = workflow; self.origin = origin; self.eventSession = eventSession
    }
}

/// The core never executes a command. Hosts explicitly map prompt/action steps to their own policy-enforcing executor.
public protocol AgentWorkflowStepExecutor: Sendable {
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String
}

public enum AgentWorkflowRunOrigin: Hashable, Codable, Sendable {
    case manual
    case trigger(String)
    case replay(UUID)
}

public enum AgentWorkflowRunStatus: String, Codable, Hashable, Sendable {
    case running, succeeded, failed, cancelled, deadlineExceeded, waitingForReply
    public var isTerminal: Bool { self != .running }
}

/// A shared runner has durably published a question. Stop the pipeline; do not
/// execute later steps or imply task completion while waiting for a human.
public struct AgentWorkflowPromptSuspension: Error, Sendable {
    public let output: String
    public init(output: String) { self.output = output }
}

private struct AgentWorkflowPipelineSuspension: Error {
    let outputs: [String]
}

public struct AgentWorkflowRun: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var workflowID: String
    public var generation: UInt64
    public var origin: AgentWorkflowRunOrigin
    public var status: AgentWorkflowRunStatus
    public var startedAt: Date
    public var finishedAt: Date?
    public var outputs: [String]
    public var failure: String?
    public init(id: UUID = UUID(), workflowID: String, generation: UInt64, origin: AgentWorkflowRunOrigin,
                status: AgentWorkflowRunStatus = .running, startedAt: Date = .now, finishedAt: Date? = nil,
                outputs: [String] = [], failure: String? = nil) {
        self.id = id; self.workflowID = workflowID; self.generation = generation; self.origin = origin; self.status = status
        self.startedAt = startedAt; self.finishedAt = finishedAt; self.outputs = outputs; self.failure = failure
    }
}

public enum AgentWorkflowReferenceResolver {
    public static func resolve(in workflow: AgentWorkflow, library: [AgentWorkflow]) throws -> [AgentWorkflow] {
        let byID = Dictionary(uniqueKeysWithValues: library.map { ($0.id.lowercased(), $0) })
        var result: [AgentWorkflow] = [], seen = Set<String>(), visiting = Set([workflow.id.lowercased()])
        try visit(workflow, byID: byID, depth: 0, seen: &seen, visiting: &visiting, result: &result)
        return result
    }

    private static func visit(_ workflow: AgentWorkflow, byID: [String: AgentWorkflow], depth: Int,
                              seen: inout Set<String>, visiting: inout Set<String>, result: inout [AgentWorkflow]) throws {
        guard depth < AgentWorkflowLimits.maximumReferenceDepth else { throw AgentWorkflowError.boundsExceeded("reference depth") }
        for id in mentionedIDs(in: workflow, library: Array(byID.values)) {
            let lower = id.lowercased(); guard let referenced = byID[lower], referenced.isEnabled else { throw AgentWorkflowError.referenceNotFound(id) }
            guard !visiting.contains(lower) else { throw AgentWorkflowError.referenceCycle }
            if seen.insert(lower).inserted {
                guard seen.count <= AgentWorkflowLimits.maximumReferences else { throw AgentWorkflowError.boundsExceeded("references") }
                visiting.insert(lower); try visit(referenced, byID: byID, depth: depth + 1, seen: &seen, visiting: &visiting, result: &result); visiting.remove(lower)
                result.append(referenced)
            }
        }
    }

    public static func mentionedIDs(in workflow: AgentWorkflow, library: [AgentWorkflow]) -> [String] {
        let prompt = workflow.steps.compactMap { if case .prompt(let text) = $0 { text } else { nil } }.joined(separator: "\n").lowercased()
        var found = Set<String>()
        let expression = try? NSRegularExpression(pattern: #"sand-workflow:([a-z0-9]+(?:-[a-z0-9]+)*)"#, options: [.caseInsensitive])
        let range = NSRange(prompt.startIndex..<prompt.endIndex, in: prompt)
        expression?.enumerateMatches(in: prompt, range: range) { match, _, _ in
            if let match, let value = Range(match.range(at: 1), in: prompt) { found.insert(String(prompt[value])) }
        }
        let candidates = library.flatMap { workflow -> [(String, String)] in
            let name = workflow.name.lowercased(); return [(workflow.id.lowercased(), workflow.id), (name, workflow.id), (name.replacingOccurrences(of: " ", with: ""), workflow.id)]
        }.sorted { $0.0.count > $1.0.count }
        for (handle, id) in candidates where !handle.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: handle)
            if prompt.range(of: "(?<![a-z0-9])@\(escaped)(?![a-z0-9])", options: [.regularExpression, .caseInsensitive]) != nil { found.insert(id.lowercased()) }
        }
        return library.filter { found.contains($0.id.lowercased()) }.map(\.id)
    }
}

public actor AgentWorkflowRuntime {
    private let executor: any AgentWorkflowStepExecutor
    private let defaultDeadline: TimeInterval
    private var generations: [String: UInt64] = [:]
    private var active: [String: (runID: UUID, task: Task<[String], Error>, scope: AgentWorkflowExecutionScope)] = [:]
    private var history: [AgentWorkflowRun] = []
    private var replayed = Set<UUID>()
    private let historyPersistence: AgentWorkflowRunPersistence?
    private let historyLease: AgentWorkflowRunLease?
    private var pendingHistory: [UUID: (run: AgentWorkflowRun, admitted: Bool)] = [:]
    private var pendingReservations = Set<UUID>()
    private var volatileSchedules: [String: AgentWorkflowScheduleCursor] = [:]
    private var queuedEvents: [UUID: (workflowID: String, scope: AgentWorkflowExecutionScope, task: Task<Void, Never>)] = [:]
    private struct EventLaunch: Sendable {
        let workflow: AgentWorkflow
        let pending: AgentWorkflowPendingEventTarget
        let session: AgentWorkflowEventSession
        let agentUnavailable: Bool
        let scope: AgentWorkflowExecutionScope
        let lease: AgentWorkflowExecutionScope.Lease
        let executionFence: AgentWorkflowEventCommitFence?
    }
    private var ambiguousEvents: [String: Task<Void, Never>] = [:]
    private let executionScope: AgentWorkflowExecutionScope

    public init(executor: any AgentWorkflowStepExecutor, defaultDeadline: TimeInterval = 15 * 60,
                executionScope: AgentWorkflowExecutionScope = .init()) {
        self.executor = executor
        self.defaultDeadline = max(0.05, min(defaultDeadline, 24 * 60 * 60))
        self.historyPersistence = nil
        self.historyLease = nil
        self.executionScope = executionScope
    }

    /// Restores bounded history and recovers only runs whose process has exited.
    public init(executor: any AgentWorkflowStepExecutor, defaultDeadline: TimeInterval = 15 * 60,
                historyURL: URL, fileManager: FileManager = .default,
                executionScope: AgentWorkflowExecutionScope = .init(),
                preserveRecoverableEvents: Bool = false,
                requireRecoveryAccountRevision: Bool = false,
                afterHistoryWrite: @escaping @Sendable () throws -> Void = {}) throws {
        self.executor = executor
        self.defaultDeadline = max(0.05, min(defaultDeadline, 24 * 60 * 60))
        let persistence = AgentWorkflowRunPersistence(url: historyURL, fileManager: fileManager,
            afterWrite: afterHistoryWrite, preserveRecoverablePending: preserveRecoverableEvents,
            requireRecoveryAccountRevision: requireRecoveryAccountRevision)
        try AgentWorkflowSafePersistence.prepare(historyURL, fileManager: fileManager)
        let processLease = try AgentWorkflowRunLease(store: historyURL)
        let restored = try persistence.snapshot()
        self.history = restored
        self.replayed = Set(restored.compactMap {
            if case .replay(let source) = $0.origin { source } else { nil }
        })
        self.generations = Dictionary(grouping: restored, by: \AgentWorkflowRun.workflowID)
            .mapValues { $0.map(\.generation).max() ?? 0 }
        self.historyPersistence = persistence
        self.historyLease = processLease
        self.executionScope = executionScope
    }

    public func runs(workflowID: String? = nil) -> [AgentWorkflowRun] {
        if let persistence = historyPersistence {
            try? flushPendingHistory()
            if pendingHistory.isEmpty, pendingReservations.isEmpty, let latest = try? persistence.snapshot() { history = latest }
        }
        return history.filter { workflowID == nil || $0.workflowID == workflowID }.sorted { $0.startedAt > $1.startedAt }
    }

    public func runManual(_ workflow: AgentWorkflow, library: [AgentWorkflow] = [], deadline: TimeInterval? = nil,
                          executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                          definitionLease: AgentWorkflowDefinitionLease? = nil) async -> AgentWorkflowRun {
        await run(workflow, origin: .manual, library: library, deadline: deadline, executionLease: executionLease, definitionLease: definitionLease)
    }

    public func fire(event: String, workflows: [AgentWorkflow], deadline: TimeInterval? = nil,
                     executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                     definitionLease: AgentWorkflowDefinitionLease? = nil) async -> [AgentWorkflowRun] {
        guard let lease = try? executionScope.capture(inheriting: executionLease) else { return [] }
        var records: [AgentWorkflowRun] = []
        for workflow in workflows where workflow.isEnabled {
            guard case .event(let expected) = workflow.trigger, expected == event else { continue }
            guard (try? lease.check()) != nil else { break }
            records.append(await run(workflow, origin: .trigger(event), library: workflows, deadline: deadline, executionLease: lease, definitionLease: definitionLease))
        }
        return records
    }

    /// Scheduler integration point: the host decides when a normalized schedule is due.
    public func fire(schedule: String, workflows: [AgentWorkflow], deadline: TimeInterval? = nil,
                     executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                     definitionLease: AgentWorkflowDefinitionLease? = nil) async -> [AgentWorkflowRun] {
        guard let lease = try? executionScope.capture(inheriting: executionLease) else { return [] }
        var records: [AgentWorkflowRun] = []
        for workflow in workflows where workflow.isEnabled {
            guard case .schedule(let expected) = workflow.trigger, expected == schedule else { continue }
            guard (try? lease.check()) != nil else { break }
            records.append(await run(workflow, origin: .trigger("schedule:\(schedule)"), library: workflows, deadline: deadline,
                                     requireTriggerMatch: false, executionLease: lease, definitionLease: definitionLease))
        }
        return records
    }

    /// Reconcile only against a verified library. The library lease covers
    /// the history write so another process cannot prune a newly edited recipe.
    public func retainScheduledWorkflows(_ ids: Set<String>, executionLease: AgentWorkflowExecutionScope.Lease,
                                         definitionLease: AgentWorkflowDefinitionLease?) throws {
        guard ids.count <= AgentWorkflowLimits.maximumWorkflows, ids.allSatisfy(AgentWorkflow.isSafeIdentifier) else {
            throw AgentWorkflowError.malformed("workflow schedules")
        }
        try executionLease.commit {
            let operation = {
                if let persistence = self.historyPersistence { try persistence.retainSchedules(ids) }
                else { self.volatileSchedules = self.volatileSchedules.filter { ids.contains($0.key) } }
            }
            if let definitionLease { try definitionLease.commit(operation) }
            else { try operation() }
        }
    }

    /// A durable cursor and its admitted run are committed together. Only the
    /// holder of that reservation executes; a missed interval is coalesced.
    public func scheduledTick(_ workflow: AgentWorkflow, library: [AgentWorkflow], now: Date, nextAfterNow: Date,
                              timeZoneIdentifier: String, allowRun: Bool, scheduleRevision: UUID? = nil,
                              executionLease: AgentWorkflowExecutionScope.Lease,
                              definitionLease: AgentWorkflowDefinitionLease?) async throws -> (next: Date, run: AgentWorkflowRun?) {
        guard workflow.isEnabled, AgentWorkflow.isSafeIdentifier(workflow.id), case .schedule(let expression) = workflow.trigger,
              !expression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, expression.count <= 256,
              now.timeIntervalSince1970.isFinite, nextAfterNow.timeIntervalSince1970.isFinite, nextAfterNow > now,
              !timeZoneIdentifier.isEmpty, timeZoneIdentifier.utf8.count <= 256 else {
            throw AgentWorkflowError.malformed("workflow schedule")
        }
        let milliseconds = workflow.createdAt.timeIntervalSince1970 * 1_000
        guard milliseconds.isFinite, milliseconds >= Double(Int64.min), milliseconds < Double(Int64.max) else {
            throw AgentWorkflowError.malformed("workflow schedule identity")
        }
        let identity = AgentWorkflowScheduleCursor(expression: expression, agentID: workflow.agentID,
            createdMilliseconds: Int64(milliseconds.rounded(.towardZero)), timeZoneIdentifier: timeZoneIdentifier,
            nextRun: nextAfterNow, scheduleRevision: scheduleRevision)
        try executionLease.check()
        let id = UUID(), origin = AgentWorkflowRunOrigin.trigger("schedule:\(expression)")
        var admitted: AgentWorkflowRun?
        let next: Date
        if let persistence = historyPersistence, let processLease = historyLease {
            try flushPendingHistory()
            do {
                let result = try executionLease.commit {
                    let operation = {
                        try persistence.schedule(runID: id, workflowID: workflow.id, identity: identity, now: now,
                            owner: processLease.id, minimumGeneration: self.generations[workflow.id] ?? 0, allowRun: allowRun)
                    }
                    if let definitionLease { return try definitionLease.commit(operation) }
                    return try operation()
                }
                history = result.history; admitted = result.run; next = result.next
            } catch {
                // A write can succeed and still report an error. Resolve the
                // exact reservation before allowing another scheduled run.
                pendingReservations.insert(id)
                if let found = try? persistence.reservation(id: id, workflowID: workflow.id, origin: origin, owner: processLease.id) {
                    pendingReservations.remove(id); history = found.1; admitted = found.0; next = nextAfterNow
                } else { throw error }
            }
        } else {
            let result: (Date, AgentWorkflowRun?) = try executionLease.commit {
                let old = volatileSchedules[workflow.id]
                let matches = old.map { $0.expression == identity.expression && $0.agentID == identity.agentID
                    && $0.createdMilliseconds == identity.createdMilliseconds && $0.timeZoneIdentifier == identity.timeZoneIdentifier
                    && $0.scheduleRevision == identity.scheduleRevision } ?? false
                if !matches { volatileSchedules[workflow.id] = identity }
                guard let cursor = volatileSchedules[workflow.id] else { throw AgentWorkflowError.malformed("workflow schedules") }
                guard allowRun, cursor.nextRun <= now, !history.contains(where: { $0.workflowID == workflow.id && $0.status == .running }) else {
                    return (cursor.nextRun, nil)
                }
                let previous = generations[workflow.id] ?? 0
                guard previous < UInt64.max else { throw AgentWorkflowError.boundsExceeded("run generation") }
                let run = AgentWorkflowRun(id: id, workflowID: workflow.id, generation: previous + 1, origin: origin)
                history.append(run); trimHistory(); volatileSchedules[workflow.id]?.nextRun = nextAfterNow
                return (nextAfterNow, run)
            }
            next = result.0; admitted = result.1
        }
        guard let admitted else { return (next, nil) }
        let result = try await runCore(workflow, origin: origin, library: library, deadline: nil, requireTriggerMatch: false,
                                       executionLease: executionLease, definitionLease: definitionLease, reservedRun: admitted)
        return (next, result)
    }

    /// Durable handoff for an already authenticated event. Only this owner
    /// may start its captured targets; a later duplicate never creates work.
    public func hasVerifiedEvent(key: String, contentDigest: String, accountID: String, trigger: String,
                                 executionLease: AgentWorkflowExecutionScope.Lease) throws -> Bool {
        guard let persistence = historyPersistence else { throw AgentWorkflowError.persistenceUnsafe }
        let lease = try executionScope.capture(inheriting: executionLease)
        return try lease.commit {
            guard let receipt = try persistence.eventReceipt(key: key) else { return false }
            guard receipt.contentDigest == contentDigest, receipt.accountID == accountID,
                  receipt.trigger == trigger else { throw AgentWorkflowError.concurrentUpdate }
            return true
        }
    }

    package func recoverableEvents(accountID: String?, executionLease: AgentWorkflowExecutionScope.Lease)
        throws -> [AgentWorkflowEventRecoveryCandidate] {
        guard let persistence = historyPersistence else { throw AgentWorkflowError.persistenceUnsafe }
        let lease = try executionScope.capture(inheriting: executionLease)
        return try lease.commit {
            try persistence.recoverableEvents(accountID: accountID).compactMap {
                AgentWorkflowEventRecoveryCandidate(key: $0.key, receipt: $0.receipt)
            }
        }
    }

    /// Retire a positively invalidated target. A transient read failure should
    /// leave the receipt untouched so that the host can retry its checks.
    package func retireRecoverableTargets(_ candidate: AgentWorkflowEventRecoveryCandidate, runIDs: Set<UUID>,
                                          accountID: String, executionLease: AgentWorkflowExecutionScope.Lease,
                                          accountFence: AgentWorkflowEventCommitFence? = nil) throws -> Bool {
        guard let persistence = historyPersistence else { throw AgentWorkflowError.persistenceUnsafe }
        let lease = try executionScope.capture(inheriting: executionLease)
        try flushPendingHistory()
        var updated: [AgentWorkflowRun]?
        try lease.commit {
            let write = {
                updated = try persistence.retireRecoverableTargets(key: candidate.key, expected: candidate.receipt,
                                                                   runIDs: runIDs, accountID: accountID)
            }
            if let accountFence { try accountFence.commit(write) } else { try write() }
        }
        guard let updated else { return false }
        history = updated
        return true
    }

    /// Adopt an abandoned receipt using the original run IDs. The host
    /// supplies restored authorization and the durable route/session checks.
    /// The runtime repeats those checks during each target's admission.
    package func adoptRecoverableEvent(
        _ candidate: AgentWorkflowEventRecoveryCandidate, accountID: String,
        targets: [AgentWorkflowVerifiedEventTarget], library: [AgentWorkflow],
        executionLease: AgentWorkflowExecutionScope.Lease, definitionLease: AgentWorkflowDefinitionLease,
        sourceFence: AgentWorkflowEventCommitFence, accountRevision: UUID? = nil,
        commitSessions: @escaping @Sendable ([WorkflowSessionRecoveryIdentity], () throws -> Void) throws -> Void
    ) throws -> Bool {
        guard let persistence = historyPersistence, let owner = historyLease else { throw AgentWorkflowError.persistenceUnsafe }
        guard candidate.accountID == accountID, candidate.targets.count == targets.count,
              candidate.metadata.accountRevision == accountRevision,
              Set(targets.map(\.workflow.id)).count == targets.count,
              try definitionLease.recoveryIdentity() == candidate.metadata.definition else {
            throw AgentWorkflowError.concurrentUpdate
        }
        try flushPendingHistory()
        var combined = try executionScope.capture(inheriting: executionLease)
        var launches: [EventLaunch] = []
        var identities: [WorkflowSessionRecoveryIdentity] = []
        let byID = Dictionary(uniqueKeysWithValues: targets.map { ($0.workflow.id, $0) })
        for pending in candidate.targets {
            guard let target = byID[pending.workflowID], !target.agentUnavailable, target.workflow.isEnabled,
                  target.workflow.trigger == .event(candidate.trigger), library.contains(target.workflow),
                  let identity = pending.recoverySession, target.recoverySession == identity,
                  target.recoveryPersona == pending.recoveryPersona,
                  target.workflow.agentID == pending.recoveryPersona?.agentID else { throw AgentWorkflowError.concurrentUpdate }
            let session = pending.bindingID.map(AgentWorkflowEventSession.binding) ?? .none
            guard session == target.session else { throw AgentWorkflowError.concurrentUpdate }
            combined = try combined.inheriting(target.lease)
            identities.append(identity)
            let parent = try executionScope.capture(inheriting: target.lease).inheriting(executionLease)
            let fence = AgentWorkflowEventCommitFence { operation in
                try sourceFence.commit { try commitSessions([identity], operation) }
            }
            launches.append(try makeEventLaunch(workflow: target.workflow, pending: pending, session: session,
                                                agentUnavailable: false, parent: parent, fence: fence))
        }

        var attemptedClaim = false
        do {
            var claimed: Bool?
            try combined.commit {
                try definitionLease.commit {
                    try sourceFence.commit {
                        try commitSessions(identities) {
                            attemptedClaim = true
                            claimed = try persistence.claimRecoverableEvent(key: candidate.key, expected: candidate.receipt,
                                                                            accountID: accountID, owner: owner)
                        }
                    }
                }
            }
            guard let claimed else { throw AgentWorkflowError.persistenceUnsafe }
            if claimed { launchEvents(key: candidate.key, launches: launches, library: library, definitionLease: definitionLease) }
            return claimed
        } catch {
            if attemptedClaim {
                do {
                    var adopted = candidate.receipt
                    adopted.owner = owner.id
                    if try persistence.eventReceipt(key: candidate.key) == adopted {
                        launchEvents(key: candidate.key, launches: launches, library: library, definitionLease: definitionLease)
                        return true
                    }
                } catch {
                    resolveEventAfterUnreadableWrite(key: candidate.key, contentDigest: candidate.contentDigest,
                        accountID: accountID, trigger: candidate.trigger, launches: launches, library: library,
                        definitionLease: definitionLease, recovery: candidate.metadata)
                }
            }
            throw error
        }
    }

    @discardableResult
    public func enqueueVerifiedEvent(key: String, contentDigest: String, accountID: String, trigger: String,
                                     targets: [AgentWorkflowVerifiedEventTarget], library: [AgentWorkflow],
                                     executionLease: AgentWorkflowExecutionScope.Lease,
                                     definitionLease: AgentWorkflowDefinitionLease,
                                     sourceFence: AgentWorkflowEventCommitFence? = nil,
                                     executionFence: AgentWorkflowEventCommitFence? = nil,
                                     recoverySource: Data? = nil, recoveryAccountRevision: UUID? = nil) throws -> Bool {
        guard let persistence = historyPersistence, let owner = historyLease else { throw AgentWorkflowError.persistenceUnsafe }
        guard recoverySource == nil || sourceFence != nil,
              recoveryAccountRevision == nil || recoverySource != nil else { throw AgentWorkflowError.persistenceUnsafe }
        guard Set(targets.map { $0.workflow.id }).count == targets.count,
              targets.allSatisfy({ $0.workflow.isEnabled && $0.workflow.trigger == .event(trigger)
                  && library.contains($0.workflow) }) else { throw AgentWorkflowError.triggerMismatch }
        try flushPendingHistory()
        // Unavailable personas and no-target receipts retain the existing
        // nonrecoverable behavior; no current authority is reconstructed.
        let canCaptureRecovery = recoverySource != nil && !targets.isEmpty && targets.allSatisfy {
            !$0.agentUnavailable && (recoveryAccountRevision == nil || $0.recoverySession != nil)
                && ($0.workflow.agentID == nil ? $0.recoveryPersona == nil : $0.recoveryPersona?.agentID == $0.workflow.agentID)
        }
        let recovery = try canCaptureRecovery ? AgentWorkflowEventRecoveryMetadata(
            definition: definitionLease.recoveryIdentity(), source: recoverySource!, accountRevision: recoveryAccountRevision) : nil
        var combined = try executionScope.capture(inheriting: executionLease)
        var launches: [EventLaunch] = []
        for target in targets {
            combined = try combined.inheriting(target.lease)
            let bindingID: UUID?
            switch target.session { case .none: bindingID = nil; case .binding(let id): bindingID = id }
            let fence: AgentWorkflowEventCommitFence?
            if let sessionFence = target.sessionFence {
                fence = .init { operation in
                    if let executionFence {
                        try executionFence.commit { try sessionFence.commit(operation) }
                    } else {
                        try sessionFence.commit(operation)
                    }
                }
            } else { fence = executionFence }
            let pending = AgentWorkflowPendingEventTarget(workflowID: target.workflow.id, runID: UUID(), bindingID: bindingID,
                recoveryPersona: canCaptureRecovery ? target.recoveryPersona : nil,
                recoverySession: canCaptureRecovery ? target.recoverySession : nil)
            let parent = try executionScope.capture(inheriting: target.lease)
            launches.append(try makeEventLaunch(workflow: target.workflow, pending: pending, session: target.session,
                                                agentUnavailable: target.agentUnavailable, parent: parent, fence: fence))
        }
        let expected = launches.map(\.pending)
        do {
            let inserted = try combined.commit {
                try definitionLease.commit {
                    var value: Bool?
                    let write = { value = try persistence.enqueueEvent(key: key, contentDigest: contentDigest, accountID: accountID,
                                                                       trigger: trigger, targets: expected, owner: owner.id, recovery: recovery) }
                    if let sourceFence { try sourceFence.commit(write) } else { try write() }
                    guard let value else { throw AgentWorkflowError.persistenceUnsafe }
                    return value
                }
            }
            if inserted { launchEvents(key: key, launches: launches, library: library, definitionLease: definitionLease) }
            return inserted
        } catch {
            do {
                if let receipt = try persistence.eventReceipt(key: key), receipt.contentDigest == contentDigest,
                   receipt.accountID == accountID, receipt.trigger == trigger {
                    if receipt.owner == owner.id && receipt.pending == expected && receipt.recovery == recovery {
                        launchEvents(key: key, launches: launches, library: library, definitionLease: definitionLease)
                        return true
                    }
                    return false
                }
            } catch {
                // A committed receipt may be temporarily unreadable. Keep its
                // original leases in memory and resolve it when storage returns.
                resolveEventAfterUnreadableWrite(key: key, contentDigest: contentDigest, accountID: accountID, trigger: trigger,
                    launches: launches, library: library, definitionLease: definitionLease, recovery: recovery)
            }
            throw error
        }
    }

    private func makeEventLaunch(workflow: AgentWorkflow, pending: AgentWorkflowPendingEventTarget,
                                 session: AgentWorkflowEventSession, agentUnavailable: Bool,
                                 parent: AgentWorkflowExecutionScope.Lease, fence: AgentWorkflowEventCommitFence?) throws -> EventLaunch {
        let scope = AgentWorkflowExecutionScope()
        return try EventLaunch(workflow: workflow, pending: pending, session: session, agentUnavailable: agentUnavailable,
                               scope: scope, lease: scope.capture(inheriting: parent), executionFence: fence)
    }

    private func resolveEventAfterUnreadableWrite(key: String, contentDigest: String, accountID: String, trigger: String,
                                                   launches: [EventLaunch], library: [AgentWorkflow],
                                                   definitionLease: AgentWorkflowDefinitionLease,
                                                   recovery: AgentWorkflowEventRecoveryMetadata?) {
        guard ambiguousEvents[key] == nil else { return }
        ambiguousEvents[key] = Task {
            await self.resolveAmbiguousEvent(key: key, contentDigest: contentDigest, accountID: accountID, trigger: trigger,
                launches: launches, library: library, definitionLease: definitionLease, recovery: recovery)
        }
    }

    private func resolveAmbiguousEvent(key: String, contentDigest: String, accountID: String, trigger: String,
                                       launches: [EventLaunch], library: [AgentWorkflow],
                                       definitionLease: AgentWorkflowDefinitionLease,
                                       recovery: AgentWorkflowEventRecoveryMetadata?) async {
        defer { ambiguousEvents[key] = nil }
        guard let persistence = historyPersistence, let owner = historyLease else { return }
        while true {
            do {
                guard let receipt = try persistence.eventReceipt(key: key) else { return }
                guard receipt.contentDigest == contentDigest, receipt.accountID == accountID, receipt.trigger == trigger else { return }
                if receipt.owner == owner.id && receipt.pending == launches.map(\.pending) && receipt.recovery == recovery {
                    launchEvents(key: key, launches: launches, library: library, definitionLease: definitionLease)
                }
                return
            } catch { await Self.eventRetryDelay() }
        }
    }

    private func launchEvents(key: String, launches: [EventLaunch], library: [AgentWorkflow],
                              definitionLease: AgentWorkflowDefinitionLease) {
        for launch in launches where queuedEvents[launch.pending.runID] == nil {
            let task = Task { await self.runQueuedEvent(key: key, launch: launch, library: library, definitionLease: definitionLease) }
            queuedEvents[launch.pending.runID] = (launch.workflow.id, launch.scope, task)
        }
    }

    private func runQueuedEvent(key: String, launch: EventLaunch, library: [AgentWorkflow],
                                definitionLease: AgentWorkflowDefinitionLease) async {
        defer { launch.scope.invalidate(); queuedEvents[launch.pending.runID] = nil }
        guard let persistence = historyPersistence, let owner = historyLease else { return }
        let origin = AgentWorkflowRunOrigin.trigger({ if case .event(let value) = launch.workflow.trigger { value } else { "" } }())
        while true {
            do {
                try launch.lease.check()
                if launch.agentUnavailable {
                    await retireQueuedEvent(key: key, target: launch.pending, owner: owner.id, cancelled: false)
                    return
                }
                try flushPendingHistory()
                let result = try launch.lease.commit {
                    try definitionLease.commit {
                        if let fence = launch.executionFence {
                            var admitted: (AgentWorkflowRun, [AgentWorkflowRun])?
                            try fence.commit {
                                admitted = try persistence.admitEvent(key: key, target: launch.pending, owner: owner.id,
                                    minimumGeneration: self.generations[launch.workflow.id] ?? 0)
                            }
                            return admitted
                        }
                        return try persistence.admitEvent(key: key, target: launch.pending, owner: owner.id,
                                                          minimumGeneration: self.generations[launch.workflow.id] ?? 0)
                    }
                }
                guard let result else { try await Task.sleep(for: .seconds(1)); continue }
                history = result.1
                _ = try await runCore(launch.workflow, origin: origin, library: library, deadline: nil,
                                      executionLease: launch.lease, definitionLease: definitionLease,
                                      reservedRun: result.0, eventSession: launch.session)
                return
            } catch {
                // A post-commit error must not cause a second admission.
                if let found = try? persistence.reservation(id: launch.pending.runID, workflowID: launch.workflow.id,
                                                            origin: origin, owner: owner.id) {
                    history = found.1
                    _ = try? await runCore(launch.workflow, origin: origin, library: library, deadline: nil,
                                           executionLease: launch.lease, definitionLease: definitionLease,
                                           reservedRun: found.0, eventSession: launch.session)
                    return
                }
                // An unavailable persona store or account fence may throw
                // an I/O error. The next iteration checks the same lease.
                let cancelled = error is CancellationError
                if cancelled || (error as? AgentWorkflowError) == .concurrentUpdate {
                    await retireQueuedEvent(key: key, target: launch.pending, owner: owner.id, cancelled: cancelled)
                    return
                }
                await Self.eventRetryDelay()
            }
        }
    }

    private func retireQueuedEvent(key: String, target: AgentWorkflowPendingEventTarget, owner: UUID, cancelled: Bool) async {
        guard let persistence = historyPersistence else { return }
        while true {
            do {
                history = try persistence.retireEvent(key: key, target: target, owner: owner, cancelled: cancelled)
                return
            } catch { await Self.eventRetryDelay() }
        }
    }

    private static func eventRetryDelay() async {
        await Task.detached { try? await Task.sleep(for: .seconds(1)) }.value
    }

    public func replay(runID: UUID, workflow: AgentWorkflow, library: [AgentWorkflow] = [], deadline: TimeInterval? = nil,
                       executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                       definitionLease: AgentWorkflowDefinitionLease? = nil) async throws -> AgentWorkflowRun {
        let lease = try executionScope.capture(inheriting: executionLease)
        try lease.check()
        if historyPersistence == nil {
            guard let previous = history.first(where: { $0.id == runID }), previous.workflowID == workflow.id,
                  previous.status.isTerminal, replayed.insert(runID).inserted else { throw AgentWorkflowError.replayRejected }
        }
        return try await runCore(workflow, origin: .replay(runID), library: library, deadline: deadline, executionLease: lease, definitionLease: definitionLease)
    }

    public func cancel(workflowID: String) {
        active[workflowID]?.scope.invalidate()
        active[workflowID]?.task.cancel()
        for value in queuedEvents.values where value.workflowID == workflowID { value.scope.invalidate(); value.task.cancel() }
    }

    public func cancel(runID: UUID) {
        for (_, value) in active where value.runID == runID { value.scope.invalidate(); value.task.cancel() }
        queuedEvents[runID]?.scope.invalidate()
        queuedEvents[runID]?.task.cancel()
    }

    public func cancelAll() {
        executionScope.invalidate()
        for value in active.values { value.scope.invalidate(); value.task.cancel() }
        for value in queuedEvents.values { value.scope.invalidate(); value.task.cancel() }
        // Keep active entries until their executor unwinds; never report an
        // ignored cancellation as success or free another run's active entry.
    }

    private func run(_ workflow: AgentWorkflow, origin: AgentWorkflowRunOrigin, library: [AgentWorkflow], deadline: TimeInterval?,
                     requireTriggerMatch: Bool = true, executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                     definitionLease: AgentWorkflowDefinitionLease? = nil) async -> AgentWorkflowRun {
        do {
            return try await runCore(workflow, origin: origin, library: library, deadline: deadline,
                                     requireTriggerMatch: requireTriggerMatch, executionLease: executionLease, definitionLease: definitionLease)
        } catch {
            return terminal(workflow, origin: origin, generation: generations[workflow.id] ?? 0,
                            status: .failed, failure: (error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    private func runCore(_ workflow: AgentWorkflow, origin: AgentWorkflowRunOrigin, library: [AgentWorkflow], deadline: TimeInterval?,
                         requireTriggerMatch: Bool = true, executionLease: AgentWorkflowExecutionScope.Lease? = nil,
                         definitionLease: AgentWorkflowDefinitionLease? = nil, reservedRun: AgentWorkflowRun? = nil,
                         eventSession: AgentWorkflowEventSession? = nil) async throws -> AgentWorkflowRun {
        let lease: AgentWorkflowExecutionScope.Lease
        do { lease = try executionScope.capture(inheriting: executionLease) }
        catch {
            if case .replay = origin, historyPersistence != nil { throw error }
            if let reservedRun { return terminal(workflow, run: reservedRun, status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription) }
            return terminal(workflow, origin: origin, generation: generations[workflow.id] ?? 0,
                            status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription)
        }
        // Matches the source product: disablement suppresses automatic surfacing/firing,
        // while an explicit Run Now remains an intentional user action.
        if case .manual = origin { } else if !workflow.isEnabled {
            if case .replay = origin, let persistence = historyPersistence, let processLease = historyLease {
                let reserved = try reserve(workflow, origin: origin, lease: lease, persistence: persistence, processLease: processLease)
                generations[workflow.id] = reserved.generation
                return terminal(workflow, run: reserved, status: .failed, failure: AgentWorkflowError.disabled.localizedDescription)
            }
            return terminal(workflow, origin: origin, generation: generations[workflow.id] ?? 0, status: .failed, failure: AgentWorkflowError.disabled.localizedDescription)
        }
        if case .manual = origin { } else if requireTriggerMatch, case .trigger(let event) = origin {
            guard case .event(let expected) = workflow.trigger, expected == event else { return terminal(workflow, origin: origin, generation: generations[workflow.id] ?? 0, status: .failed, failure: AgentWorkflowError.triggerMismatch.localizedDescription) }
        }
        let run: AgentWorkflowRun
        if let reservedRun {
            run = reservedRun
        } else if let persistence = historyPersistence, let processLease = historyLease {
            run = try reserve(workflow, origin: origin, lease: lease, persistence: persistence, processLease: processLease)
        } else {
            let generation = (generations[workflow.id] ?? 0) &+ 1
            run = AgentWorkflowRun(workflowID: workflow.id, generation: generation, origin: origin)
            history.append(run); trimHistory()
        }
        active[workflow.id]?.scope.invalidate()
        active[workflow.id]?.task.cancel()
        active.removeValue(forKey: workflow.id)
        let generation = run.generation; generations[workflow.id] = generation
        guard !Task.isCancelled, (try? lease.check()) != nil else {
            return terminal(workflow, run: run, status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription)
        }
        let runScope = AgentWorkflowExecutionScope()
        let stepLease: AgentWorkflowExecutionScope.Lease
        do { stepLease = try runScope.capture(inheriting: lease) }
        catch { return terminal(workflow, run: run, status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription) }
        defer { runScope.invalidate() }
        let executor = self.executor
        let task = Task<[String], Error> {
            let references = try AgentWorkflowReferenceResolver.resolve(in: workflow, library: library)
            return try await Self.withDeadline(deadline ?? self.defaultDeadline) {
                var outputs: [String] = []
                for (index, step) in workflow.steps.enumerated() {
                    try stepLease.check()
                    let output: String
                    do {
                        output = try await executor.execute(.init(workflowID: workflow.id, agentID: workflow.agentID, runID: run.id, generation: generation,
                            stepIndex: index, step: step, referencedWorkflows: references, priorOutputs: outputs,
                            executionLease: stepLease, workflow: workflow, origin: origin, definitionLease: definitionLease,
                            eventSession: eventSession))
                    } catch let pending as AgentWorkflowPromptSuspension {
                        try stepLease.check()
                        guard pending.output.utf8.count <= AgentWorkflowLimits.maximumBodyBytes,
                              outputs.reduce(0, { $0 + $1.utf8.count }) + pending.output.utf8.count <= AgentWorkflowLimits.maximumBodyBytes
                        else { throw AgentWorkflowError.boundsExceeded("step outputs") }
                        throw AgentWorkflowPipelineSuspension(outputs: outputs + [pending.output])
                    }
                    try stepLease.check()
                    guard output.utf8.count <= AgentWorkflowLimits.maximumBodyBytes,
                          outputs.reduce(0, { $0 + $1.utf8.count }) + output.utf8.count <= AgentWorkflowLimits.maximumBodyBytes
                    else { throw AgentWorkflowError.boundsExceeded("step outputs") }
                    outputs.append(output)
                }
                return outputs
            }
        }
        active[workflow.id] = (run.id, task, runScope)
        do {
            let outputs = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                runScope.invalidate()
                task.cancel()
            }
            return try lease.commit {
                guard generations[workflow.id] == generation else { return terminal(workflow, run: run, status: .failed, failure: AgentWorkflowError.staleGeneration.localizedDescription) }
                active.removeValue(forKey: workflow.id)
                return terminal(workflow, run: run, status: .succeeded, outputs: outputs)
            }
        } catch {
            if generations[workflow.id] == generation { active.removeValue(forKey: workflow.id) }
            if error is CancellationError || task.isCancelled || (try? lease.check()) == nil {
                return terminal(workflow, run: run, status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription)
            }
            if let workflowError = error as? AgentWorkflowError, workflowError == .deadlineExceeded {
                return terminal(workflow, run: run, status: .deadlineExceeded, failure: AgentWorkflowError.deadlineExceeded.localizedDescription)
            }
            if let pending = error as? AgentWorkflowPipelineSuspension {
                do {
                    return try lease.commit {
                        guard generations[workflow.id] == generation else { throw CancellationError() }
                        return terminal(workflow, run: run, status: .waitingForReply, outputs: pending.outputs)
                    }
                } catch { return terminal(workflow, run: run, status: .cancelled, failure: AgentWorkflowError.cancelled.localizedDescription) }
            }
            return terminal(workflow, run: run, status: .failed,
                failure: (error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    private func terminal(_ workflow: AgentWorkflow, origin: AgentWorkflowRunOrigin, generation: UInt64,
                          status: AgentWorkflowRunStatus, failure: String?) -> AgentWorkflowRun {
        terminal(workflow, run: .init(workflowID: workflow.id, generation: generation, origin: origin), status: status, failure: failure)
    }
    private func terminal(_ workflow: AgentWorkflow, run: AgentWorkflowRun, status: AgentWorkflowRunStatus,
                          outputs: [String] = [], failure: String? = nil) -> AgentWorkflowRun {
        var result = run
        result.status = status
        result.finishedAt = .now
        result.outputs = outputs
        result.failure = failure.map { Self.utf8Prefix($0, maximumBytes: AgentWorkflowLimits.maximumRunFailureBytes) }
        let admitted = history.contains { $0.id == run.id && $0.status == .running }
        if let index = history.firstIndex(where: { $0.id == result.id }) { history[index] = result }
        else { history.append(result) }
        if historyPersistence == nil { trimHistory() }
        do {
            if let persistence = historyPersistence, let processLease = historyLease {
                history = try persistence.finish(result, owner: processLease.id, admitted: admitted)
                pendingHistory[result.id] = nil
            }
        }
        catch {
            pendingHistory[result.id] = (result, admitted)
            result.status = .failed
            result.failure = Self.utf8Prefix(String(describing: error), maximumBytes: AgentWorkflowLimits.maximumRunFailureBytes)
            if let index = history.firstIndex(where: { $0.id == result.id }) { history[index] = result }
        }
        return result
    }

    private func trimHistory() {
        if history.count > AgentWorkflowLimits.maximumRuns {
            history.removeFirst(history.count - AgentWorkflowLimits.maximumRuns)
        }
    }

    private func flushPendingHistory() throws {
        guard let persistence = historyPersistence, let processLease = historyLease else { return }
        for id in pendingReservations.sorted(by: { $0.uuidString < $1.uuidString }) {
            history = try persistence.abandonReservation(id: id, owner: processLease.id)
            pendingReservations.remove(id)
        }
        for item in pendingHistory.values.sorted(by: { $0.run.startedAt < $1.run.startedAt }) {
            history = try persistence.finish(item.run, owner: processLease.id, admitted: item.admitted)
            pendingHistory[item.run.id] = nil
        }
    }

    private func reserve(_ workflow: AgentWorkflow, origin: AgentWorkflowRunOrigin, lease: AgentWorkflowExecutionScope.Lease,
                         persistence: AgentWorkflowRunPersistence, processLease: AgentWorkflowRunLease) throws -> AgentWorkflowRun {
        try flushPendingHistory()
        let id = UUID()
        do {
            let reserved = try lease.commit {
                try persistence.reserve(runID: id, workflowID: workflow.id, origin: origin, owner: processLease.id,
                                        minimumGeneration: generations[workflow.id] ?? 0)
            }
            history = reserved.1
            return reserved.0
        } catch {
            if let workflowError = error as? AgentWorkflowError, workflowError == .replayRejected { throw error }
            // An atomic write may have committed despite its reported error.
            // Re-read this exact reservation before deciding whether to run.
            pendingReservations.insert(id)
            if let found = try? persistence.reservation(id: id, workflowID: workflow.id, origin: origin, owner: processLease.id) {
                pendingReservations.remove(id); history = found.1
                return found.0
            }
            throw error
        }
    }

    private static func utf8Prefix(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var end = value.startIndex
        var bytes = 0
        while end < value.endIndex {
            let next = value.index(after: end)
            let scalarBytes = value[end..<next].utf8.count
            guard bytes + scalarBytes <= maximumBytes else { break }
            bytes += scalarBytes
            end = next
        }
        return String(value[..<end])
    }

    private static func withDeadline<T: Sendable>(_ seconds: TimeInterval, operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                let nanoseconds = UInt64(max(0.001, min(seconds, 24 * 60 * 60)) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanoseconds); throw AgentWorkflowError.deadlineExceeded
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }
}
