import Foundation
import Testing
import UserNotifications
import FiliconAgents
@testable import Filicon

@MainActor private final class FakeWorkflowNotificationBackend: WorkflowLocalNotificationBackend {
    var isAvailable = true
    var status: UNAuthorizationStatus = .authorized
    var holdAuthorization = false
    private(set) var authorizationPending = false
    private var authorizationCompletion: (@Sendable (UNAuthorizationStatus) -> Void)?
    var submitted: [(id: String, title: String, body: String, agentID: UUID?)] = []
    var removed: [String] = []
    private var completion: (@Sendable (Error?) -> Void)?
    func authorizationStatus(completion: @escaping @Sendable (UNAuthorizationStatus) -> Void) {
        if holdAuthorization { authorizationPending = true; authorizationCompletion = completion }
        else { completion(status) }
    }
    func completeAuthorization() {
        authorizationPending = false
        let callback = authorizationCompletion; authorizationCompletion = nil; callback?(status)
    }
    func submit(identifier: String, title: String, body: String, agentID: UUID?,
                completion: @escaping @Sendable (Error?) -> Void) {
        submitted.append((identifier, title, body, agentID)); self.completion = completion
    }
    func remove(identifier: String) { removed.append(identifier) }
    func complete(_ error: Error? = nil) { let callback = completion; completion = nil; callback?(error) }
}

@Suite("Workflow system notification transport", .timeLimit(.minutes(1)))
@MainActor struct WorkflowSystemNotificationTests {
    @Test(arguments: ["accepted", "permission", "unavailable", "cancel", "account", "definition", "system-error", "status-cancel", "status-account"])
    func submissionRespectsSystemResultAndRevocation(scenario: String) async throws {
        let root = TestScratch.directory.appending(path: "workflow-system-notification-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = UUID(), scope = AgentWorkflowExecutionScope()
        let json = #"{"title":"Exact title","body":"Exact local body"}"#
        let workflow = try AgentWorkflow(id: "notify", agentID: agent, name: "Notify", steps: [.action(name: "notify", payload: json)]).validated()
        let url = root.appending(path: "workflows.json")
        try AgentWorkflowCodec.serialize(.init(workflows: [workflow])).write(to: url, options: .atomic)
        let store = try AgentWorkflowStore(persistenceURL: url)
        let request = AgentWorkflowActionRequest(workflowID: workflow.id, runID: UUID(), action: .notify,
            payload: json, priorOutputs: [], agentID: agent, generation: 1, workflow: workflow,
            executionLease: try scope.capture(), definitionLease: try #require(try await store.verifiedSnapshot().definitionLease))
        let plan = try AgentWorkflowActionReviewPlan(accountID: "local", request: request)
        let backend = FakeWorkflowNotificationBackend()
        if scenario == "permission" { backend.status = .denied }
        if scenario == "unavailable" { backend.isAvailable = false }
        if ["status-cancel", "status-account"].contains(scenario) { backend.holdAuthorization = true }
        let service = SystemNotificationService(workflowBackend: backend)
        service.activateNotificationTransport(scopeID: "local")
        let delivery = Task { try await service.deliverWorkflowAction(plan) }
        defer { delivery.cancel() }
        if ["permission", "unavailable"].contains(scenario) {
            await #expect(throws: WorkflowNotificationError.self) { try await delivery.value }
            #expect(backend.submitted.isEmpty)
            return
        }
        let deadline = ContinuousClock.now + .seconds(5)
        if ["status-cancel", "status-account"].contains(scenario) {
            while !backend.authorizationPending, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(backend.authorizationPending)
            if scenario == "status-cancel" { delivery.cancel() }
            else { service.activateNotificationTransport(scopeID: "different"); backend.completeAuthorization() }
            await #expect(throws: (any Error).self) { try await delivery.value }
            if scenario == "status-cancel" { backend.completeAuthorization() }
            #expect(backend.submitted.isEmpty)
            return
        }
        while backend.submitted.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let sent = try #require(backend.submitted.first)
        #expect(sent.title == "Exact title" && sent.body == "Exact local body" && sent.agentID == agent)
        #expect(sent.id == "workflow-\(request.runID.uuidString)-0")
        switch scenario {
        case "cancel": delivery.cancel()
        case "account": service.activateNotificationTransport(scopeID: "different"); backend.complete()
        case "definition":
            try "changed".write(to: url, atomically: true, encoding: .utf8)
            backend.complete()
        case "system-error": backend.complete(WorkflowNotificationError.permissionDenied)
        default: backend.complete()
        }
        if scenario == "accepted" { try await delivery.value; #expect(backend.removed.isEmpty) }
        else { await #expect(throws: (any Error).self) { try await delivery.value } }
        if ["cancel", "account", "definition"].contains(scenario) {
            while backend.removed.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(backend.removed.contains(sent.id))
        }
        if scenario == "cancel" { backend.complete() }
    }
}
