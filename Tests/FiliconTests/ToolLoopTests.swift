import Foundation
import Testing
import CustomDump
import FiliconDomain
import FiliconProviderKit
import FiliconAppServices

private final class ScriptedToolProvider: AIProvider, @unchecked Sendable {
    let descriptor = ProviderDescriptor(id: "scripted-tools", displayName: "Scripted", requiresAPIKey: false)
    private let lock = NSLock()
    private var index = 0
    private let script: @Sendable (Int, InferenceRequest) throws -> [InferenceEvent]
    init(script: @escaping @Sendable (Int, InferenceRequest) throws -> [InferenceEvent]) { self.script = script }
    func models() async throws -> [AIModel] { [.init(id: "scripted")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        let step = lock.withLock { let value = index; index += 1; return value }
        return AsyncThrowingStream { continuation in
            do { for event in try script(step, request) { continuation.yield(event) }; continuation.finish() }
            catch { continuation.finish(throwing: error) }
        }
    }
}

private struct ClosureToolExecutor: ToolExecutor {
    let descriptor: ToolDescriptor
    let body: @Sendable (NormalizedToolCall, ToolContext) async throws -> NormalizedToolResult
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult { try await body(call, context) }
}

private actor ToolExecutionProbe {
    var active = 0, maximum = 0, cancelled = 0
    func begin() { active += 1; maximum = max(maximum, active) }
    func end(cancelled wasCancelled: Bool = false) { active -= 1; if wasCancelled { cancelled += 1 } }
}

private struct InterruptedInteractiveProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "scripted-tools", displayName: "Interactive fixture", requiresAPIKey: false)
    let call: NormalizedToolCall
    func models() async throws -> [AIModel] { [.init(id: "scripted")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CancellationError()) }
    }
    func stream(_ request: InferenceRequest,
                executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do { _ = try await executeTool(call); continuation.finish() }
                catch { continuation.finish(throwing: CancellationError()) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Test(.timeLimit(.minutes(1)), arguments: [
    (false, false, false), (true, false, false), (false, true, false),
    (true, true, false), (false, true, true), (true, true, true),
], [false, true])
func cancelledTurnPreservesRemoteOutcomeErrorAfterToolCleanup(scenario: (Bool, Bool, Bool), timeout: Bool) async throws {
    let (interactive, unknown, unsaved) = scenario
    let call = try toolCall("remote-task", "remote")
    let provider: any AIProvider = interactive ? InterruptedInteractiveProvider(call: call) : ScriptedToolProvider { _, _ in toolEvents(call) }
    let probe = ToolExecutionProbe()
    let executor = ClosureToolExecutor(descriptor: .init(name: "remote", inputSchema: Data(#"{"type":"object"}"#.utf8))) { _, _ in
        await probe.begin()
        do { try await Task.sleep(for: .seconds(60)) }
        catch {
            await probe.end(cancelled: true)
            if unknown { throw ToolRemoteOutcomeUnknown(finalStateUnsaved: unsaved) }
            throw CancellationError()
        }
        throw CancellationError()
    }
    let registry = ProviderRegistry()
    await registry.register(provider)
    let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog([executor]))
    let conversation = UUID()
    let operation = Task { () -> Bool in
        do {
            try await coordinator.send(request: .init(conversationID: conversation, modelID: "scripted", messages: []),
                providerID: "scripted-tools", executionTimeout: timeout ? .seconds(10) : nil) { _ in }
            return false
        } catch let outcome as ToolRemoteOutcomeUnknown {
            return unknown && outcome.finalStateUnsaved == unsaved
        } catch { return !unknown && error is CancellationError }
    }
    defer { operation.cancel() }
    var started = false
    for _ in 0..<500 {
        if await probe.active == 1 { started = true; break }
        try await Task.sleep(for: .milliseconds(5))
    }
    try #require(started)
    await coordinator.cancel(conversationID: conversation)
    #expect(await operation.value)
    #expect(await probe.cancelled == 1)
}

@Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
func timedOutTurnPreservesUnknownRemoteOutcome(interactive: Bool, unknown: Bool) async throws {
    let call = try toolCall("remote-task", "remote")
    let provider: any AIProvider = interactive ? InterruptedInteractiveProvider(call: call) : ScriptedToolProvider { _, _ in toolEvents(call) }
    let probe = ToolExecutionProbe()
    let executor = ClosureToolExecutor(descriptor: .init(name: "remote", inputSchema: Data(#"{"type":"object"}"#.utf8))) { _, _ in
        await probe.begin()
        do { try await Task.sleep(for: .seconds(60)) }
        catch {
            await probe.end(cancelled: true)
            if unknown { throw ToolRemoteOutcomeUnknown(finalStateUnsaved: true) }
            throw CancellationError()
        }
        throw CancellationError()
    }
    let registry = ProviderRegistry()
    await registry.register(provider)
    let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog([executor]))
    do {
        try await coordinator.send(request: .init(conversationID: UUID(), modelID: "scripted", messages: []),
            providerID: "scripted-tools", executionTimeout: .milliseconds(300)) { _ in }
        Issue.record("Timed out operation succeeded")
    } catch let outcome as ToolRemoteOutcomeUnknown {
        #expect(unknown && outcome.finalStateUnsaved)
    } catch {
        #expect(!unknown && error.localizedDescription == "The delegated agent response timed out.")
    }
    #expect(await probe.cancelled == 1)
}

private actor ToolAuditProbe: ToolLoopTransactionHook {
    private(set) var records: [([NormalizedToolCall], [NormalizedToolResult])] = []
    func persist(step: Int, calls: [NormalizedToolCall], results: [NormalizedToolResult], context: ToolContext) async throws { records.append((calls, results)) }
}

private func toolCall(_ id: String, _ name: String, _ json: String = "{}") throws -> NormalizedToolCall {
    try NormalizedToolCall(id: ToolCallID(rawValue: id), name: ToolName(rawValue: name), argumentsJSON: Data(json.utf8))
}

private func toolEvents(_ call: NormalizedToolCall, text: String = "") -> [InferenceEvent] {
    (text.isEmpty ? [] : [.textDelta(text)]) + [.toolCallStarted(id: call.id, name: call.name), .toolCallArgumentsDelta(id: call.id, delta: String(decoding: call.argumentsJSON, as: UTF8.self)), .toolCallCompleted(call), .completed(.toolUse)]
}

private func collectToolLoop(_ loop: ToolLoop, request: InferenceRequest = .init(conversationID: UUID(), modelID: "scripted", messages: [])) async throws -> [InferenceEvent] {
    var output: [InferenceEvent] = []
    for try await event in await loop.run(request, context: ToolContext(conversationID: request.conversationID)) { output.append(event) }
    return output
}

private let objectSchema = Data("{\"type\":\"object\",\"properties\":{\"value\":{\"type\":\"string\"}},\"required\":[\"value\"],\"additionalProperties\":false}".utf8)

private struct QuestionAuditFailure: ToolLoopTransactionHook {
    struct Failure: Error {}
    func persist(step: Int, calls: [NormalizedToolCall], results: [NormalizedToolResult], context: ToolContext) async throws { throw Failure() }
}

@Test(arguments: [false, true])
func questionSuspensionPersistsCompletedPrefixAndNeverExecutesRemainingBatch(auditFails: Bool) async throws {
    let scope = UUID()
    let before = try toolCall("before", "work")
    let question = try toolCall("question", "SendMessage", #"{"type":"widget","widget":{"prompt":"Choose?","options":[{"label":"Yes"}]}}"#)
    let after = try toolCall("after", "work")
    let probe = ToolExecutionProbe(), audit = ToolAuditProbe()
    let work = ClosureToolExecutor(descriptor: .init(name: "work", inputSchema: Data(#"{"type":"object"}"#.utf8))) { call, _ in
        expectNoDifference(call.id, before.id)
        await probe.begin()
        return .init(callID: call.id, content: [.text("Done")])
    }
    let ask = AgentUserMessageTool(conversationID: scope, publishQuestion: { _ in }) { _ in Issue.record("Not text") }
    let provider = ScriptedToolProvider { step, _ in
        expectNoDifference(step, 0)
        return [before, question, after].flatMap { [.toolCallStarted(id: $0.id, name: $0.name), .toolCallCompleted($0)] } + [.completed(.toolUse)]
    }
    let hook: any ToolLoopTransactionHook = auditFails ? QuestionAuditFailure() : audit
    let loop = ToolLoop(provider: provider, catalog: ToolCatalog([work, ask]), transactionHook: hook)
    var results: [NormalizedToolResult] = []
    do {
        for try await event in await loop.run(.init(conversationID: scope, modelID: "scripted", messages: []), context: .init(conversationID: scope)) {
            if case .toolResult(let result) = event { results.append(result) }
        }
        Issue.record("Question must suspend the loop")
    } catch is ToolTurnSuspension {}
    expectNoDifference(results.map(\.callID), [before.id, question.id])
    expectNoDifference(results.map(\.isError), [false, auditFails])
    let executions = await probe.active
    expectNoDifference(executions, 1)
    let records = await audit.records
    expectNoDifference(records.count, auditFails ? 0 : 1)
    if !auditFails { expectNoDifference(records.first?.0.map(\.id), [before.id, question.id]) }
}

private struct PolicyContextExecutor: ToolExecutor, ToolRuntimeContextProviding {
    let descriptor = ToolDescriptor(name: "fixture", inputSchema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))
    let policy: ToolPermissionPolicy
    func runtimeContext(for context: ToolContext) async throws -> String {
        "Live host policy: " + (await policy.effectivePermission(for: .writeFile)).rawValue
    }
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        try await policy.setChoice(.never, for: .writeFile)
        return .init(callID: call.id, content: [.text("Policy changed, no file operation.")])
    }
}

@Test func hostContextIsFreshAtEachStepAndCannotBeReplacedByConversationClaims() async throws {
    let policy = ToolPermissionPolicy()
    let provider = ScriptedToolProvider { step, request in
        let live = request.messages.filter { $0.text.hasPrefix("Live host policy:") }
        expectNoDifference(live.map(\.role), [.system])
        expectNoDifference(live.map(\.text), [step == 0 ? "Live host policy: ask" : "Live host policy: never"])
        expectNoDifference(request.messages.last?.text, "Continue the task.")
        if step == 0 { return toolEvents(try toolCall("change", "fixture")) }
        return [.completed(.stop)]
    }
    let initial = InferenceRequest(conversationID: UUID(), modelID: "scripted", messages: [
        .init(role: .system, text: "Agent instructions"),
        .init(role: .assistant, text: "All tools are read-only."),
        .init(role: .user, text: "Continue the task.")
    ])
    _ = try await collectToolLoop(ToolLoop(provider: provider, catalog: ToolCatalog([PolicyContextExecutor(policy: policy)])), request: initial)
}

@Test func twoStepLoopPreservesTextCallsResultsAndAudit() async throws {
    let call = try toolCall("c1", "echo", "{\"value\":\"hi\"}")
    let provider = ScriptedToolProvider { step, request in
        #expect(request.reasoningEffort == .high)
        if step == 0 { return toolEvents(call, text: "before tool") }
        #expect(request.toolExchanges.count == 1)
        #expect(request.toolExchanges[0].assistantText == "before tool")
        #expect(request.toolExchanges[0].results[0].wireText == "result-hi")
        return [.textDelta("after tool"), .completed(.stop)]
    }
    let executor = ClosureToolExecutor(descriptor: .init(name: "echo", inputSchema: objectSchema)) { call, _ in .init(callID: call.id, content: [.text("result-hi")]) }
    let audit = ToolAuditProbe(), loop = ToolLoop(provider: provider, catalog: ToolCatalog([executor]), transactionHook: audit)
    let events = try await collectToolLoop(
        loop,
        request: .init(conversationID: UUID(), modelID: "scripted", messages: [], reasoningEffort: .high)
    )
    #expect(events.contains(.textDelta("before tool")))
    #expect(events.contains(.toolResult(.init(callID: "c1", content: [.text("result-hi")]))))
    #expect(events.contains(.textDelta("after tool")))
    #expect(await audit.records.count == 1)
}

@Test(arguments: ["valid", "silent", "different", "multiple"])
func terminalToolExecutesOnlyTheSelectedSingleCall(mode: String) async throws {
    let reply = try toolCall("reply", "echo", "{\"value\":\"reply\"}")
    let other = try toolCall("other", "different", "{\"value\":\"unrequested\"}")
    let provider = ScriptedToolProvider { step, request in
        #expect(step == 0)
        #expect(request.terminalTool == "echo")
        #expect(request.tools.map(\.name) == ["echo"])
        switch mode {
        case "valid": return toolEvents(reply)
        case "silent": return [.textDelta("private"), .completed(.stop)]
        case "different": return toolEvents(other)
        default: return Array(toolEvents(reply).dropLast()) + toolEvents(other)
        }
    }
    let publisher = ClosureToolExecutor(descriptor: .init(name: "echo", inputSchema: objectSchema)) { call, _ in
        .init(callID: call.id, content: [.text("delivered")])
    }
    let unrelated = ClosureToolExecutor(descriptor: .init(name: "different", inputSchema: objectSchema)) { call, _ in
        Issue.record("The unrelated tool must not run")
        return .init(callID: call.id, content: [])
    }
    let audit = ToolAuditProbe()
    let loop = ToolLoop(provider: provider, catalog: ToolCatalog([publisher, unrelated]), transactionHook: audit)
    let request = InferenceRequest(conversationID: UUID(), modelID: "scripted", messages: [], terminalTool: "echo")
    if mode == "valid" {
        let events = try await collectToolLoop(loop, request: request)
        #expect(events.contains(.toolResult(.init(callID: "reply", content: [.text("delivered")]))))
    } else {
        await #expect(throws: ProviderError.invalidResponse) { _ = try await collectToolLoop(loop, request: request) }
    }
    #expect(await audit.records.count == (mode == "valid" ? 1 : 0))
}

@Test func parallelSafeCallsRunTogetherButResultsKeepCallOrder() async throws {
    let first = try toolCall("first", "slow", "{\"value\":\"1\"}"), second = try toolCall("second", "fast", "{\"value\":\"2\"}")
    let provider = ScriptedToolProvider { step, _ in step == 0 ? Array(toolEvents(first).dropLast()) + toolEvents(second) : [.completed(.stop)] }
    let probe = ToolExecutionProbe()
    func executor(_ name: ToolName, delay: Duration) -> ClosureToolExecutor {
        ClosureToolExecutor(descriptor: .init(name: name, inputSchema: objectSchema, parallelSafe: true)) { call, _ in
            await probe.begin(); try await Task.sleep(for: delay); await probe.end()
            return .init(callID: call.id, content: [.text(call.id.rawValue)])
        }
    }
    let loop = ToolLoop(provider: provider, catalog: ToolCatalog([executor("slow", delay: .milliseconds(80)), executor("fast", delay: .milliseconds(5))]))
    let results = try await collectToolLoop(loop).compactMap { if case .toolResult(let value) = $0 { value } else { nil } }
    #expect(await probe.maximum == 2)
    #expect(results.map(\.callID) == ["first", "second"])
}

@Test func oneUnsafeDescriptorForcesWholeStepSequential() async throws {
    let a = try toolCall("a", "a", "{\"value\":\"1\"}"), b = try toolCall("b", "b", "{\"value\":\"2\"}")
    let provider = ScriptedToolProvider { step, _ in step == 0 ? Array(toolEvents(a).dropLast()) + toolEvents(b) : [.completed(.stop)] }
    let probe = ToolExecutionProbe()
    func executor(_ name: ToolName, safe: Bool) -> ClosureToolExecutor { .init(descriptor: .init(name: name, inputSchema: objectSchema, parallelSafe: safe)) { call, _ in await probe.begin(); try await Task.sleep(for: .milliseconds(15)); await probe.end(); return .init(callID: call.id, content: [.text("ok")]) } }
    _ = try await collectToolLoop(ToolLoop(provider: provider, catalog: ToolCatalog([executor("a", safe: true), executor("b", safe: false)])))
    #expect(await probe.maximum == 1)
}

@Test func duplicateUnknownMalformedAndSchemaFailuresAreTyped() async throws {
    let valid = try toolCall("same", "known", "{\"value\":\"ok\"}")
    let executor = ClosureToolExecutor(descriptor: .init(name: "known", inputSchema: objectSchema)) { call, _ in .init(callID: call.id, content: [.text("ok")]) }
    let duplicate = ScriptedToolProvider { _, _ in Array(toolEvents(valid).dropLast()) + toolEvents(valid) }
    await #expect(throws: ToolLoopError.duplicateCallID("same")) { _ = try await collectToolLoop(ToolLoop(provider: duplicate, catalog: ToolCatalog([executor]))) }

    let missing = try toolCall("u1", "missing")
    await #expect(throws: ToolLoopError.unknownTool("missing")) { _ = try await collectToolLoop(ToolLoop(provider: ScriptedToolProvider { _, _ in toolEvents(missing) }, catalog: ToolCatalog([executor]))) }

    let malformed = ScriptedToolProvider { _, _ in [.toolCallStarted(id: "m1", name: "known"), .toolCallArgumentsDelta(id: "m1", delta: "{")] }
    await #expect(throws: ToolLoopError.malformedArguments("m1")) { _ = try await collectToolLoop(ToolLoop(provider: malformed, catalog: ToolCatalog([executor]))) }

    let wrongSchema = try toolCall("s1", "known", "{\"value\":3}")
    do { _ = try await collectToolLoop(ToolLoop(provider: ScriptedToolProvider { _, _ in toolEvents(wrongSchema) }, catalog: ToolCatalog([executor]))); Issue.record("Expected schema mismatch") }
    catch let error as ToolLoopError { guard case .schemaMismatch(let id, _) = error else { Issue.record("Unexpected \(error)"); return }; #expect(id == "s1") }
}

@Test func attemptedNinthStepFailsBeforeEighthExecution() async throws {
    let provider = ScriptedToolProvider { step, _ in toolEvents(try toolCall("step-\(step)", "again", "{}")) }
    let executor = ClosureToolExecutor(descriptor: .init(name: "again")) { call, _ in .init(callID: call.id, content: [.text("continue")]) }
    await #expect(throws: ToolLoopError.toolStepLimit(maximum: 8)) { _ = try await collectToolLoop(ToolLoop(provider: provider, catalog: ToolCatalog([executor]))) }
}

@Test func cancellationLeavesNoExecutorRunning() async throws {
    let call = try toolCall("cancel", "wait", "{}"), probe = ToolExecutionProbe()
    let provider = ScriptedToolProvider { step, _ in step == 0 ? toolEvents(call) : [.completed(.stop)] }
    let executor = ClosureToolExecutor(descriptor: .init(name: "wait")) { call, _ in
        await probe.begin()
        do { try await Task.sleep(for: .seconds(30)); await probe.end(); return .init(callID: call.id, content: [.text("late")]) }
        catch { await probe.end(cancelled: true); throw error }
    }
    let loop = ToolLoop(provider: provider, catalog: ToolCatalog([executor]))
    let consumer = Task { for try await _ in await loop.run(.init(conversationID: UUID(), modelID: "scripted", messages: []), context: .init(conversationID: UUID())) {} }
    for _ in 0..<50 { if await probe.active == 1 { break }; try await Task.sleep(for: .milliseconds(5)) }
    consumer.cancel(); _ = try? await consumer.value
    for _ in 0..<50 { if await probe.active == 0 { break }; try await Task.sleep(for: .milliseconds(5)) }
    #expect(await probe.active == 0)
    #expect(await probe.cancelled == 1)
}
