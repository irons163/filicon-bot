import Foundation
import XCTest
@testable import FiliconMCP

private actor TaskFixture: MCPGuardedTransport, MCPInteractiveTransport, MCPTransportRetirementObserving {
    enum Scenario { case working, slowWorking, repeatedInput, changedInput, mismatchedID, unexpectedTask, invalidHandle, creationBlocked, plainBlocked, plainTimeout, legacyPlainBlocked, plainNetworkFailure, legacyProcessExit, plainRPCFailure, taskNetworkFailure, taskProcessExit, cancelBlocked, completedOnCreation, cancelledOnCreation }
    let scenario: Scenario
    let retirement = MCPReplyFence()
    private(set) var methods: [String] = []
    private var polls = 0
    private var creationWaiter: CheckedContinuation<Void, Never>?
    private var cancellationWaiter: CheckedContinuation<Void, Never>?
    private(set) var cancellationStarted = false
    init(_ scenario: Scenario) { self.scenario = scenario }
    func retirementFence() async -> MCPReplyFence? { retirement }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async { retirement.invalidate() }
    func releaseCreation() { creationWaiter?.resume(); creationWaiter = nil }
    func releaseCancellation() { cancellationWaiter?.resume(); cancellationWaiter = nil }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: serverRequestHandler)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        if request.method == "tasks/cancel", scenario == .cancelBlocked {
            cancellationStarted = true
            await withCheckedContinuation { cancellationWaiter = $0 }
        }
        try authority.commit { methods.append(request.method) }
        if request.method == "initialize" {
            if [.legacyPlainBlocked, .legacyProcessExit].contains(scenario) { return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)])) }
            return .init(id: request.id, error: .init(code: -32601, message: "modern only"))
        }
        if request.method == "server/discover" {
            let extensions: [String: MCPJSONValue] = [.unexpectedTask, .plainBlocked, .plainTimeout, .plainNetworkFailure, .plainRPCFailure].contains(scenario) ? [:] : ["io.modelcontextprotocol/tasks": .object([:])]
            return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)]),
                "capabilities": .object(["tools": .object([:]), "extensions": .object(extensions)])]))
        }
        if request.method == "tools/list" {
            return .init(id: request.id, result: .object(["tools": .array([
                .object(["name": .string("example"), "inputSchema": .object(["type": .string("object")])])
            ])]))
        }
        if request.method == "tools/call" {
            let capabilities = request.params?.objectValue?["_meta"]?.objectValue?["io.modelcontextprotocol/clientCapabilities"]?.objectValue
            guard [.unexpectedTask, .plainBlocked, .plainTimeout, .legacyPlainBlocked, .plainNetworkFailure, .legacyProcessExit, .plainRPCFailure].contains(scenario) || capabilities?["extensions"]?.objectValue?["io.modelcontextprotocol/tasks"] != nil else {
                return .init(id: request.id, error: .init(code: -32021, message: "missing capability"))
            }
            if scenario == .creationBlocked || scenario == .plainBlocked { await withCheckedContinuation { creationWaiter = $0 } }
            if scenario == .legacyPlainBlocked { try await Task.sleep(for: .seconds(60)) }
            if scenario == .plainTimeout { throw MCPError.timeout }
            if scenario == .plainNetworkFailure { throw URLError(.networkConnectionLost) }
            if scenario == .legacyProcessExit { throw MCPError.processExited(1) }
            if scenario == .plainRPCFailure { return .init(id: request.id, error: .init(code: -32602, message: "invalid arguments")) }
            if scenario == .invalidHandle { return .init(id: request.id, result: .object(["resultType": .string("task"), "taskId": .string("different-secret")])) }
            if scenario == .completedOnCreation { return .init(id: request.id, result: task("completed", creation: true)) }
            if scenario == .cancelledOnCreation { return .init(id: request.id, result: task("cancelled", creation: true)) }
            return .init(id: request.id, result: task("working", creation: true))
        }
        if request.method == "tasks/update" || request.method == "tasks/cancel" {
            return .init(id: request.id, result: .object(["resultType": .string("complete")]))
        }
        if request.method == "tasks/get" {
            polls += 1
            if scenario == .taskNetworkFailure { throw URLError(.networkConnectionLost) }
            if scenario == .taskProcessExit { throw MCPError.processExited(1) }
            switch scenario {
            case .working, .slowWorking, .unexpectedTask, .invalidHandle, .creationBlocked, .plainBlocked, .plainTimeout, .legacyPlainBlocked, .plainNetworkFailure, .legacyProcessExit, .plainRPCFailure, .taskNetworkFailure, .taskProcessExit, .cancelBlocked, .completedOnCreation, .cancelledOnCreation: return .init(id: request.id, result: task("working"))
            case .mismatchedID:
                var value = task("working").objectValue!; value["taskId"] = .string("different-secret")
                return .init(id: request.id, result: .object(value))
            case .repeatedInput, .changedInput:
                if polls >= 3 { return .init(id: request.id, result: task("completed")) }
                let changed = scenario == .changedInput && polls == 2
                var value = task("input_required").objectValue!
                value["inputRequests"] = .object(["question": .object(["method": .string("elicitation/create"),
                    "params": .object(["mode": .string("form"), "message": .string(changed ? "changed" : "original"),
                                       "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])])])])
                return .init(id: request.id, result: .object(value))
            }
        }
        throw MCPError.unavailable("Unexpected fixture request")
    }
    private func task(_ status: String, creation: Bool = false) -> MCPJSONValue {
        var object: [String: MCPJSONValue] = ["taskId": .string("synthetic-task-secret"), "status": .string(status),
            "createdAt": .string("2026-11-18T00:00:00Z"), "lastUpdatedAt": .string("2026-11-18T00:00:00Z"),
            "ttlMs": .number(30_000), "pollIntervalMs": .number(0), "resultType": .string(creation ? "task" : "complete")]
        if scenario == .slowWorking { object["pollIntervalMs"] = .number(60_000) }
        if status == "completed" { object["result"] = .object(["content": .array([.object(["type": .string("text"), "text": .string("done")])])]) }
        return .object(object)
    }
}

private struct TaskFixtureFactory: MCPConnectionFactory {
    let fixture: TaskFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: fixture, supportsElicitationForm: true)
    }
}

private actor TaskPromptCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private actor TaskTestGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var started = false
    private(set) var finished = false
    func wait() async { started = true; await withCheckedContinuation { waiter = $0 } }
    func release() { waiter?.resume(); waiter = nil }
    func complete() { finished = true }
}

final class MCPTaskExecutionTests: XCTestCase {
    private func client(_ fixture: TaskFixture) -> MCPClient {
        MCPClient(serverIdentifier: "task-fixture", transport: fixture, supportsElicitationForm: true)
    }
    private func waitFor(_ method: String, fixture: TaskFixture) async throws {
        for _ in 0..<100 {
            if await fixture.methods.contains(method) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for fixture method \(method)")
    }

    private func authorizedWorkingTask() async throws -> (TaskFixture, MCPService, Task<MCPToolResult, any Error>) {
        let fixture = TaskFixture(.working)
        let service = MCPService(factory: TaskFixtureFactory(fixture: fixture))
        let config = try MCPServerConfig(identifier: "task-stop", displayName: "Synthetic task service",
            transport: .stdio(executable: "/usr/bin/true", arguments: [], environmentReferences: [:], workingDirectory: nil))
        try await service.replaceConfigs([config])
        let catalog = await service.catalog()
        let descriptor = try XCTUnwrap(catalog.tools.first)
        let version = try XCTUnwrap(catalog.configurationVersions[config.identifier])
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: config.identifier, accountIdentifier: "synthetic-account",
            conversationIdentifier: "synthetic-conversation", toolName: "example", arguments: arguments, configurationVersion: version)
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: descriptor, policy: .init()) else {
            throw MCPError.unavailable("Expected fixture approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let operation = Task {
            try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt, expectedConfigurationVersion: version)
        }
        try await waitFor("tasks/get", fixture: fixture)
        return (fixture, service, operation)
    }

    func testRepeatedInputIsPromptedAndAnsweredOnce() async throws {
        let fixture = TaskFixture(.repeatedInput), counter = TaskPromptCounter(), client = client(fixture)
        let result = try await client.callTool(name: "example", arguments: .object([:])) { _ in
            await counter.increment()
            return .result(.object(["action": .string("decline")]))
        }
        let count = await counter.count, methods = await fixture.methods
        XCTAssertEqual(count, 1)
        XCTAssertEqual(methods.filter { $0 == "tasks/update" }.count, 1)
        XCTAssertEqual(result.content.first?.text, "done")
        await client.close()
    }

    func testTaskThroughAuthorizedService() async throws {
        let fixture = TaskFixture(.repeatedInput), counter = TaskPromptCounter()
        let service = MCPService(factory: TaskFixtureFactory(fixture: fixture))
        let config = try MCPServerConfig(identifier: "task-service", displayName: "Synthetic task service",
            transport: .stdio(executable: "/usr/bin/true", arguments: [], environmentReferences: [:], workingDirectory: nil))
        try await service.replaceConfigs([config])
        let catalog = await service.catalog()
        let descriptor = try XCTUnwrap(catalog.tools.first)
        let version = try XCTUnwrap(catalog.configurationVersions[config.identifier])
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: config.identifier, accountIdentifier: "synthetic-account",
            conversationIdentifier: "synthetic-conversation", toolName: "example", arguments: arguments, configurationVersion: version)
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: descriptor, policy: .init()) else {
            return XCTFail("Expected approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let result = try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt,
            expectedConfigurationVersion: version) { _ in
                await counter.increment()
                return .result(.object(["action": .string("decline")]))
            }
        let count = await counter.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(result.content.first?.text, "done")
        await service.disconnectAll()
    }

    func testChangedInputKeyAndMismatchedTaskAreRejected() async throws {
        for scenario in [TaskFixture.Scenario.changedInput, .mismatchedID] {
            let fixture = TaskFixture(scenario), client = client(fixture)
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                    .result(.object(["action": .string("decline")]))
                }
                XCTFail("Invalid task status must fail")
            } catch let error as MCPError {
                XCTAssertEqual(error, .remoteTaskProtocolOutcomeUnknown)
                XCTAssertFalse(String(describing: error).contains("secret"))
            }
            await client.close()
        }
    }

    func testInvalidOrUnadvertisedTaskDoesNotTriggerFollowup() async throws {
        for scenario in [TaskFixture.Scenario.unexpectedTask, .invalidHandle] {
            let fixture = TaskFixture(scenario), client = client(fixture)
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:]))
                XCTFail("An invalid or unadvertised task must not be followed")
            } catch let error as MCPError {
                XCTAssertEqual(error, .remoteTaskProtocolOutcomeUnknown)
                XCTAssertFalse(String(describing: error).contains("secret"))
            }
            let methods = await fixture.methods
            XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
            XCTAssertFalse(methods.contains("tasks/get"))
            XCTAssertFalse(methods.contains("tasks/cancel"))
            await client.close()
        }
    }

    func testTerminalCreationDoesNotStartUnnecessaryPolling() async throws {
        let completed = TaskFixture(.completedOnCreation), completedClient = client(completed)
        let result = try await completedClient.callTool(name: "example", arguments: .object([:]))
        XCTAssertEqual(result.content.first?.text, "done")
        let completedMethods = await completed.methods
        XCTAssertFalse(completedMethods.contains("tasks/get"))
        await completedClient.close()

        let cancelled = TaskFixture(.cancelledOnCreation), cancelledClient = client(cancelled)
        do {
            _ = try await cancelledClient.callTool(name: "example", arguments: .object([:]))
            XCTFail("A cancelled task must not return success")
        } catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let cancelledMethods = await cancelled.methods
        XCTAssertFalse(cancelledMethods.contains("tasks/get"))
        XCTAssertFalse(cancelledMethods.contains("tasks/cancel"))
        await cancelledClient.close()
    }

    func testLocalCancellationRequestsRemoteCancellationOnce() async throws {
        let fixture = TaskFixture(.working), client = client(fixture)
        let local = MCPReplyFence(), authorization = MCPReplyFence()
        let operation = Task {
            try await client.callTool(name: "example", arguments: .object([:]),
                authority: MCPReplyAuthority().adding(local).adding(authorization),
                cancellationAuthority: MCPReplyAuthority().adding(authorization), serverRequestHandler: nil)
        }
        try await waitFor("tasks/get", fixture: fixture)
        local.invalidate()
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("A cancelled task must not return success")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteTaskOutcomeUnknown)
            XCTAssertTrue(error.localizedDescription.contains("check its outcome"))
        }
        try await waitFor("tasks/cancel", fixture: fixture)
        let methods = await fixture.methods
        XCTAssertEqual(methods.filter { $0 == "tasks/cancel" }.count, 1)
        await client.close()
    }

    func testCancellationBeforeTaskHandleWarnsRemoteOutcomeIsUnknown() async throws {
        let fixture = TaskFixture(.creationBlocked), client = client(fixture)
        let operation = Task { try await client.callTool(name: "example", arguments: .object([:])) }
        try await waitFor("tools/call", fixture: fixture)
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("A cancelled task must not return success")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteTaskOutcomeUnknown)
            XCTAssertTrue(error.localizedDescription.contains("check its outcome"))
        }
        await fixture.releaseCreation()
        try await Task.sleep(for: .milliseconds(100))
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/get"))
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testCancellingPlainToolAfterHandoffReportsUnknownOutcome() async throws {
        let fixture = TaskFixture(.plainBlocked), client = client(fixture)
        let operation = Task { try await client.callTool(name: "example", arguments: .object([:])) }
        try await waitFor("tools/call", fixture: fixture)
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("An interrupted tool call cannot be reported as a known outcome")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteTaskOutcomeUnknown)
        }
        await fixture.releaseCreation()
        let methods = await fixture.methods
        XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testCancellingLegacyToolAfterHandoffReportsUnknownOutcome() async throws {
        let fixture = TaskFixture(.legacyPlainBlocked), client = client(fixture)
        let operation = Task { try await client.callTool(name: "example", arguments: .object([:])) }
        try await waitFor("tools/call", fixture: fixture)
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("An interrupted legacy tool call cannot be reported as a known outcome")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteTaskOutcomeUnknown)
        }
        await fixture.releaseCreation()
        let methods = await fixture.methods
        XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testTaskPollingTransportFailureRemainsTypedUnknownOutcome() async throws {
        for scenario in [TaskFixture.Scenario.taskNetworkFailure, .taskProcessExit] {
            let fixture = TaskFixture(scenario), client = client(fixture)
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:]))
                XCTFail("A disconnected outstanding task cannot have a known outcome")
            } catch let error as MCPError {
                XCTAssertEqual(error, .remoteToolTransportOutcomeUnknown)
            } catch { XCTFail("Expected typed unknown outcome, got \(type(of: error))") }
            let methods = await fixture.methods
            XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
            XCTAssertLessThanOrEqual(methods.filter { $0 == "tasks/cancel" }.count, 1)
            await client.close()
        }
    }

    func testToolTransportFailureAfterHandoffReportsUnknownOutcome() async throws {
        for scenario in [TaskFixture.Scenario.plainNetworkFailure, .legacyProcessExit] {
            let fixture = TaskFixture(scenario), client = client(fixture)
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:]))
                XCTFail("A tool transport failure after handoff has an unknown outcome")
            } catch let error as MCPError {
                XCTAssertEqual(error, .remoteToolTransportOutcomeUnknown)
            } catch {
                XCTFail("Expected a typed unknown outcome, got \(type(of: error))")
            }
            let methods = await fixture.methods
            XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
            await client.close()
        }
    }

    func testExplicitToolRPCErrorRemainsAnRPCError() async throws {
        let fixture = TaskFixture(.plainRPCFailure), client = client(fixture)
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:]))
            XCTFail("The explicit error response must not succeed")
        } catch let error as MCPError {
            XCTAssertEqual(error, .rpc(code: -32602, message: "invalid arguments"))
        }
        await client.close()
    }

    func testServiceRetiresConnectionAfterUnknownTransportOutcome() async throws {
        let fixture = TaskFixture(.plainNetworkFailure)
        let service = MCPService(factory: TaskFixtureFactory(fixture: fixture))
        let config = try MCPServerConfig(identifier: "network-loss", displayName: "Synthetic",
            transport: .stdio(executable: "/usr/bin/true", arguments: [], environmentReferences: [:], workingDirectory: nil))
        try await service.replaceConfigs([config])
        _ = await service.catalog()
        do {
            _ = try await service.callTool(server: config.identifier, name: "example", arguments: .object([:]))
            XCTFail("A failed tool transport must not report success")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteToolTransportOutcomeUnknown)
        }
        let fence = await fixture.retirementFence()
        let closedFence = try XCTUnwrap(fence)
        XCTAssertThrowsError(try MCPReplyAuthority().adding(closedFence).commit {})
        await service.disconnectAll()
    }

    func testServiceRetiresConnectionAfterInvalidTaskResponse() async throws {
        for scenario in [TaskFixture.Scenario.mismatchedID, .unexpectedTask, .invalidHandle] {
            let fixture = TaskFixture(scenario)
            let service = MCPService(factory: TaskFixtureFactory(fixture: fixture))
            let config = try MCPServerConfig(identifier: "invalid-task", displayName: "Synthetic",
                transport: .stdio(executable: "/usr/bin/true", arguments: [], environmentReferences: [:], workingDirectory: nil))
            try await service.replaceConfigs([config])
            _ = await service.catalog()
            do {
                _ = try await service.callTool(server: config.identifier, name: "example", arguments: .object([:]))
                XCTFail("An invalid task response cannot establish its outcome")
            } catch let error as MCPError {
                XCTAssertEqual(error, .remoteTaskProtocolOutcomeUnknown)
            }
            let observedFence = await fixture.retirementFence()
            let fence = try XCTUnwrap(observedFence)
            XCTAssertThrowsError(try MCPReplyAuthority().adding(fence).commit {})
            await service.disconnectAll()
        }
    }

    func testPlainToolTimeoutAfterHandoffReportsUnknownOutcome() async throws {
        let fixture = TaskFixture(.plainTimeout), client = client(fixture)
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:]))
            XCTFail("A tool timeout after handoff has an unknown outcome")
        } catch let error as MCPError {
            XCTAssertEqual(error, .remoteTaskOutcomeUnknown)
        }
        let methods = await fixture.methods
        XCTAssertEqual(methods.filter { $0 == "tools/call" }.count, 1)
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testTimedOutCancellationCannotSendLate() async throws {
        let fixture = TaskFixture(.cancelBlocked), client = client(fixture)
        let operation = Task { try await client.callTool(name: "example", arguments: .object([:])) }
        try await waitFor("tasks/get", fixture: fixture)
        operation.cancel()
        _ = try? await operation.value
        let started = await fixture.cancellationStarted
        XCTAssertTrue(started)
        await fixture.releaseCancellation()
        try await Task.sleep(for: .milliseconds(100))
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testRevokedAuthorizationBlocksRemoteCancellation() async throws {
        let fixture = TaskFixture(.working), client = client(fixture)
        let authorization = MCPReplyFence()
        let operation = Task {
            try await client.callTool(name: "example", arguments: .object([:]),
                authority: MCPReplyAuthority().adding(authorization),
                cancellationAuthority: MCPReplyAuthority().adding(authorization), serverRequestHandler: nil)
        }
        try await waitFor("tasks/get", fixture: fixture)
        authorization.invalidate()
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("A revoked remote task must not return success")
        } catch let error as MCPError { XCTAssertEqual(error, .remoteTaskOutcomeUnknown) }
        try await Task.sleep(for: .milliseconds(350))
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testServiceCancellationSignalsOriginalRemoteTask() async throws {
        let (fixture, service, operation) = try await authorizedWorkingTask()
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("A stopped remote task must not return success")
        } catch let error as MCPError { XCTAssertEqual(error, .remoteTaskOutcomeUnknown) }
        try await waitFor("tasks/cancel", fixture: fixture)
        let methods = await fixture.methods
        XCTAssertEqual(methods.filter { $0 == "tasks/cancel" }.count, 1)
        await service.disconnectAll()
    }

    func testRemovedServiceCannotSendTaskCancellation() async throws {
        let (fixture, service, operation) = try await authorizedWorkingTask()
        try await service.replaceConfigs([])
        _ = try? await operation.value
        try await Task.sleep(for: .milliseconds(200))
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await service.disconnectAll()
    }

    func testRevocationInterruptsLongPollingDelay() async throws {
        let fixture = TaskFixture(.slowWorking), client = client(fixture), done = TaskTestGate()
        let authorization = MCPReplyFence()
        let operation = Task {
            _ = try? await client.callTool(name: "example", arguments: .object([:]),
                authority: MCPReplyAuthority().adding(authorization), serverRequestHandler: nil)
            await done.complete()
        }
        try await waitFor("tools/call", fixture: fixture)
        try await Task.sleep(for: .milliseconds(100))
        authorization.invalidate()
        for _ in 0..<50 {
            if await done.finished { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let finished = await done.finished
        if !finished { operation.cancel() }
        XCTAssertTrue(finished, "Revocation must interrupt a long server-suggested delay")
        _ = await operation.value
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/get"))
        XCTAssertFalse(methods.contains("tasks/cancel"))
        await client.close()
    }

    func testCancelledInputDoesNotSendLateResponse() async throws {
        let fixture = TaskFixture(.repeatedInput), client = client(fixture), gate = TaskTestGate()
        let operation = Task {
            try await client.callTool(name: "example", arguments: .object([:])) { _ in
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            }
        }
        for _ in 0..<100 {
            if await gate.started { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let started = await gate.started
        XCTAssertTrue(started)
        operation.cancel()
        _ = try? await operation.value
        await gate.release()
        try await Task.sleep(for: .milliseconds(100))
        let methods = await fixture.methods
        XCTAssertFalse(methods.contains("tasks/update"))
        await client.close()
    }
}
