import Foundation

public enum AgentExecutionLane: Sendable {
    /// Default to protecting work unless the host explicitly classifies it.
    case user, background
}

public struct AgentExecutionSuperseded: LocalizedError, Sendable {
    let groupMemberAttempt: GroupMemberExecutionAttempt?
    public init() { groupMemberAttempt = nil }
    init(groupMemberAttempt: GroupMemberExecutionAttempt?) { self.groupMemberAttempt = groupMemberAttempt }
    public var errorDescription: String? {
        "Interrupted by higher-priority work."
    }
}

/// One execution lane per agent in a running app. Different origins retain
/// separate history and permissions; sharing a lane shares neither of those.
/// Cancellation never releases an active lane before its operation unwinds.
public actor AgentExecutionScheduler {
    public struct Snapshot: Equatable, Sendable {
        public let isActive: Bool
        public let queuedCount: Int
    }

    private struct Submission {
        let token: UUID
        let lane: AgentExecutionLane
        let priority: Bool
        let groupMemberAttempt: GroupMemberExecutionAttempt?
        let run: @Sendable () async -> Void
        let reject: @Sendable () -> Void
    }
    private struct Active {
        let token: UUID
        let task: Task<Void, Never>
        let lane: AgentExecutionLane
        let groupMemberAttempt: GroupMemberExecutionAttempt?
        var superseded = false
    }
    private var active: [UUID: Active] = [:]
    private var pending: [UUID: [Submission]] = [:]
    private var priorityRegistrations: [UUID: Task<AgentExecutionProcessLock.PriorityLease?, any Error>] = [:]
    private let makeID: @Sendable () -> UUID
    private let crossProcessDirectory: URL?

    public init(crossProcessDirectory: URL? = nil, makeID: @escaping @Sendable () -> UUID = { UUID() }) {
        self.crossProcessDirectory = crossProcessDirectory
        self.makeID = makeID
    }

    public func withExclusiveAccess<Value: Sendable>(
        agentID: UUID,
        lane: AgentExecutionLane = .user,
        priority: Bool = false,
        groupMemberAttempt: GroupMemberExecutionAttempt? = nil,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if let groupMemberAttempt {
            guard groupMemberAttempt.agentID == agentID else { throw CancellationError() }
            try await groupMemberAttempt.validate()
        }
        let token = makeID()
        var priorityLease: AgentExecutionProcessLock.PriorityLease?
        if priority, let directory = crossProcessDirectory {
            let registration = Task { try await AgentExecutionProcessLock.advertisePriority(directory: directory, agentID: agentID) }
            priorityRegistrations[token] = registration
            do {
                priorityLease = try await withTaskCancellationHandler { try await registration.value } onCancel: { registration.cancel() }
                guard priorityRegistrations.removeValue(forKey: token) != nil else {
                    priorityLease?.release()
                    throw CancellationError()
                }
            } catch {
                priorityRegistrations[token] = nil
                throw error
            }
        }
        defer { priorityLease?.release() }
        let lease = priorityLease
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let submission = Submission(token: token, lane: lane, priority: priority, groupMemberAttempt: groupMemberAttempt, run: {
                    do {
                        let result = try await AgentExecutionProcessLock.run(directory: self.crossProcessDirectory, agentID: agentID,
                            lane: lane, priority: priority, priorityLease: lease,
                            supersede: { await self.supersedeBackground(agentID: agentID, token: token) },
                            abort: { await self.cancel(agentID: agentID, token: token) }) {
                            try Task.checkCancellation()
                            try await groupMemberAttempt?.beginExecution()
                            let result = try await operation()
                            try Task.checkCancellation()
                            return result
                        }
                        try Task.checkCancellation()
                        continuation.resume(returning: result)
                    } catch {
                        let superseded = await self.supersession(agentID: agentID, token: token)
                        if let superseded { continuation.resume(throwing: superseded) }
                        else { continuation.resume(throwing: error) }
                    }
                }, reject: { continuation.resume(throwing: CancellationError()) })
                if priority {
                    // Never jump ahead of queued user work or older priority
                    // messages. Only ordinary background entries are bypassed.
                    let index = pending[agentID]?.lastIndex(where: { $0.lane == .user || $0.priority }).map { $0 + 1 } ?? 0
                    pending[agentID, default: []].insert(submission, at: index)
                    if let current = active[agentID] { supersedeBackground(agentID: agentID, token: current.token) }
                } else { pending[agentID, default: []].append(submission) }
                startNext(agentID: agentID)
            }
        } onCancel: {
            Task { await self.cancel(agentID: agentID, token: token) }
        }
    }

    public func snapshot(agentID: UUID) -> Snapshot {
        .init(isActive: active[agentID] != nil, queuedCount: pending[agentID]?.count ?? 0)
    }

    /// Account transitions cancel queued and active work, but do not unlock an
    /// active operation early. A new account must wait for that work to stop.
    public func cancelAll() {
        let registrations = Array(priorityRegistrations.values)
        priorityRegistrations.removeAll()
        for registration in registrations { registration.cancel() }
        let queued = pending.values.flatMap { $0 }
        pending.removeAll()
        for submission in queued { submission.reject() }
        for id in Array(active.keys) {
            active[id]?.superseded = false
            active[id]?.groupMemberAttempt?.close()
            active[id]?.task.cancel()
        }
    }

    private func startNext(agentID: UUID) {
        guard active[agentID] == nil, var queue = pending[agentID], !queue.isEmpty else { return }
        let submission = queue.removeFirst()
        pending[agentID] = queue.isEmpty ? nil : queue
        let task = Task {
            await submission.run()
            finish(agentID: agentID, token: submission.token)
        }
        active[agentID] = .init(token: submission.token, task: task, lane: submission.lane,
            groupMemberAttempt: submission.groupMemberAttempt)
    }

    private func supersession(agentID: UUID, token: UUID) -> AgentExecutionSuperseded? {
        guard let current = active[agentID], current.token == token, current.superseded else { return nil }
        return .init(groupMemberAttempt: current.groupMemberAttempt)
    }

    private func supersedeBackground(agentID: UUID, token: UUID) {
        guard let current = active[agentID], current.token == token,
              current.lane == .background, !current.task.isCancelled else { return }
        active[agentID]?.superseded = true
        current.groupMemberAttempt?.close()
        current.task.cancel()
    }

    private func finish(agentID: UUID, token: UUID) {
        guard active[agentID]?.token == token else { return }
        active[agentID] = nil
        startNext(agentID: agentID)
    }

    private func cancel(agentID: UUID, token: UUID) {
        if let running = active[agentID], running.token == token {
            active[agentID]?.superseded = false
            running.groupMemberAttempt?.close()
            running.task.cancel()
        } else if let index = pending[agentID]?.firstIndex(where: { $0.token == token }),
                  let submission = pending[agentID]?.remove(at: index) {
            if pending[agentID]?.isEmpty == true { pending[agentID] = nil }
            submission.reject()
        }
    }
}
