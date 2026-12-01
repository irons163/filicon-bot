import Foundation
import Testing
@testable import FiliconAgents

private actor DurableScheduleCounter: AgentWorkflowStepExecutor {
    private(set) var calls: [UUID] = []
    func execute(_ request: AgentWorkflowStepRequest) async throws -> String {
        calls.append(request.runID)
        return "done"
    }
}

private final class ScheduledWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func afterWrite() throws {
        let fail = lock.withLock { count += 1; return count == 2 }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
}

@Suite("Durable workflow schedule admission")
struct WorkflowDurableScheduleTests {
    private func flow(_ id: String = "scheduled") -> AgentWorkflow {
        .init(id: id, agentID: UUID(uuidString: "00000000-0000-0000-0000-000000000055"), name: id,
              trigger: .schedule("@every 1m"), steps: [.prompt("test")],
              createdAt: Date(timeIntervalSince1970: 1_000), updatedAt: Date(timeIntervalSince1970: 1_000))
    }
    private func root() -> URL { FileManager.default.temporaryDirectory.appending(path: "workflow-durable-schedule-\(UUID())") }

    @Test func cursorSurvivesRestartAndCoalescesMissedIntervals() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), probe = DurableScheduleCounter(), workflow = flow()
        let scope = AgentWorkflowExecutionScope(), lease = try scope.capture()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        let initial = try await first.scheduledTick(workflow, library: [workflow], now: start,
            nextAfterNow: start.addingTimeInterval(60), timeZoneIdentifier: "UTC", allowRun: true,
            executionLease: lease, definitionLease: nil)
        #expect(initial.run == nil && initial.next == start.addingTimeInterval(60))
        let reopened = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        let later = start.addingTimeInterval(300)
        let due = try await reopened.scheduledTick(workflow, library: [workflow], now: later,
            nextAfterNow: later.addingTimeInterval(60), timeZoneIdentifier: "UTC", allowRun: true,
            executionLease: lease, definitionLease: nil)
        #expect(due.run?.status == .succeeded && due.next == later.addingTimeInterval(60))
        let retry = try await first.scheduledTick(workflow, library: [workflow], now: later,
            nextAfterNow: later.addingTimeInterval(60), timeZoneIdentifier: "UTC", allowRun: true,
            executionLease: lease, definitionLease: nil)
        #expect(retry.run == nil && retry.next == due.next)
        #expect(await probe.calls == [due.run!.id])
    }

    @Test func committedAdmissionWithReportedWriteErrorRunsOnlyOnce() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), probe = DurableScheduleCounter(), fault = ScheduledWriteFault()
        let workflow = flow(), lease = try AgentWorkflowExecutionScope().capture()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let runtime = try AgentWorkflowRuntime(executor: probe, historyURL: file, afterHistoryWrite: { try fault.afterWrite() })
        _ = try await runtime.scheduledTick(workflow, library: [workflow], now: start, nextAfterNow: start.addingTimeInterval(60),
            timeZoneIdentifier: "UTC", allowRun: true, executionLease: lease, definitionLease: nil)
        let due = start.addingTimeInterval(60)
        let result = try await runtime.scheduledTick(workflow, library: [workflow], now: due, nextAfterNow: due.addingTimeInterval(60),
            timeZoneIdentifier: "UTC", allowRun: true, executionLease: lease, definitionLease: nil)
        #expect(result.run?.status == .succeeded)
        let second = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        let retry = try await second.scheduledTick(workflow, library: [workflow], now: due, nextAfterNow: due.addingTimeInterval(60),
            timeZoneIdentifier: "UTC", allowRun: true, executionLease: lease, definitionLease: nil)
        #expect(retry.run == nil && retry.next == due.addingTimeInterval(60))
        #expect(await probe.calls == [result.run!.id])
    }

    @Test func ownerExitAfterAdmissionDoesNotRepeatTheSameOccurrence() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), workflow = flow(), probe = DurableScheduleCounter()
        let persistence = AgentWorkflowRunPersistence(url: file, fileManager: .default)
        var owner: AgentWorkflowRunLease? = try AgentWorkflowRunLease(store: file)
        let start = Date(timeIntervalSince1970: 1_800_000_000), due = start.addingTimeInterval(60)
        var identity = AgentWorkflowScheduleCursor(expression: "@every 1m", agentID: workflow.agentID,
            createdMilliseconds: 1_000_000, timeZoneIdentifier: "UTC", nextRun: due)
        let first = try persistence.schedule(runID: UUID(), workflowID: workflow.id, identity: identity, now: start,
                                             owner: try #require(owner).id, minimumGeneration: 0, allowRun: true)
        #expect(first.run == nil)
        identity.nextRun = due.addingTimeInterval(60)
        let admitted = try persistence.schedule(runID: UUID(), workflowID: workflow.id, identity: identity, now: due,
                                                owner: try #require(owner).id, minimumGeneration: 0, allowRun: true)
        #expect(admitted.run?.status == .running)
        owner = nil // Simulate release of the kernel-held process lifetime after exit.
        let restarted = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        let recovered = try #require(await restarted.runs().first)
        #expect(recovered.id == admitted.run?.id && recovered.status == .failed)
        #expect(recovered.failure == "Interrupted by app restart.")
        let retry = try await restarted.scheduledTick(workflow, library: [workflow], now: due,
            nextAfterNow: due.addingTimeInterval(60), timeZoneIdentifier: "UTC", allowRun: true,
            executionLease: try AgentWorkflowExecutionScope().capture(), definitionLease: nil)
        #expect(retry.run == nil && retry.next == due.addingTimeInterval(60))
        #expect(await probe.calls.isEmpty)
    }

    @Test func legacyHistoryUpgradesAndMalformedCursorsFailClosed() async throws {
        let root = root(); try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "runs.json"), workflow = flow(), probe = DurableScheduleCounter()
        try Data(#"{"schemaVersion":1,"runs":[]}"#.utf8).write(to: file)
        let runtime = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        _ = try await runtime.scheduledTick(workflow, library: [workflow], now: now, nextAfterNow: now.addingTimeInterval(60),
            timeZoneIdentifier: "UTC", allowRun: false, executionLease: try AgentWorkflowExecutionScope().capture(), definitionLease: nil)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        // A history without recovery metadata stays readable by the previous release.
        #expect(object["schemaVersion"] as? Int == AgentWorkflowRunDocument.legacyCompatibleSchemaVersion)
        object["schedules"] = NSNull()
        let corrupt = try JSONSerialization.data(withJSONObject: object)
        try corrupt.write(to: file)
        #expect(throws: AgentWorkflowError.malformed("workflow schedules")) {
            _ = try AgentWorkflowRuntime(executor: probe, historyURL: file)
        }
        #expect(try Data(contentsOf: file) == corrupt)
    }

    @Test func staleDefinitionCannotCreateOrAdvanceCursor() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try AgentWorkflowStore(persistenceURL: root.appending(path: "workflows.json"))
        let workflow = flow(); _ = try await store.create(workflow)
        let old = try await store.verifiedSnapshot()
        var changed = workflow; changed.name = "Updated"
        _ = try await store.update(workflow.id, with: changed)
        let runtime = try AgentWorkflowRuntime(executor: DurableScheduleCounter(), historyURL: root.appending(path: "runs.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await #expect(throws: AgentWorkflowError.concurrentUpdate) {
            try await runtime.scheduledTick(workflow, library: old.workflows, now: now, nextAfterNow: now.addingTimeInterval(60),
                timeZoneIdentifier: "UTC", allowRun: true, executionLease: try AgentWorkflowExecutionScope().capture(),
                definitionLease: old.definitionLease)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "runs.json").path))
    }
}
