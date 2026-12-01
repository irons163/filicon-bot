import Foundation
import FiliconDomain
import FiliconProviderKit

public typealias ProviderHandoffFence = @Sendable (_ operation: () throws -> Void) throws -> Void

public enum ToolLoopError: LocalizedError, Equatable, Sendable {
    case duplicateTool(ToolName)
    case duplicateCallID(ToolCallID)
    case unknownTool(ToolName)
    case malformedArguments(ToolCallID)
    case schemaMismatch(callID: ToolCallID, detail: String)
    case resultCallIDMismatch(expected: ToolCallID, actual: ToolCallID)
    case toolStepLimit(maximum: Int)

    public var errorDescription: String? {
        switch self {
        case .duplicateTool(let name): "A scoped tool cannot replace an existing tool: \(name.rawValue)."
        case .duplicateCallID(let id): "Duplicate tool call ID: \(id.rawValue)."
        case .unknownTool(let name): "Unknown tool: \(name.rawValue)."
        case .malformedArguments(let id): "Tool \(id.rawValue) did not provide one complete JSON object."
        case .schemaMismatch(let id, let detail): "Tool \(id.rawValue) arguments failed schema validation: \(detail)"
        case .resultCallIDMismatch(let expected, let actual): "Tool result ID \(actual.rawValue) does not match \(expected.rawValue)."
        case .toolStepLimit(let maximum): "Tool loop exceeded its \(maximum)-step limit."
        }
    }
}

public actor ToolCatalog {
    private var executors: [ToolName: any ToolExecutor]
    public init(_ executors: [any ToolExecutor] = []) { self.executors = Dictionary(uniqueKeysWithValues: executors.map { ($0.descriptor.name, $0) }) }
    public func register(_ executor: any ToolExecutor) { executors[executor.descriptor.name] = executor }
    public func replace(with values: [any ToolExecutor]) { executors = Dictionary(uniqueKeysWithValues: values.map { ($0.descriptor.name, $0) }) }
    public func snapshot(for context: ToolContext, additionalTools: [any ToolExecutor] = []) throws -> ToolCatalogSnapshot {
        var scoped = executors
        for executor in additionalTools {
            guard scoped[executor.descriptor.name] == nil else { throw ToolLoopError.duplicateTool(executor.descriptor.name) }
            scoped[executor.descriptor.name] = executor
        }
        return ToolCatalogSnapshot(executors: scoped)
    }
}

public struct ToolCatalogSnapshot: Sendable {
    fileprivate let executors: [ToolName: any ToolExecutor]
    public var descriptors: [ToolDescriptor] { executors.values.map(\.descriptor).sorted { $0.name.rawValue < $1.name.rawValue } }
    fileprivate func executor(named name: ToolName) -> (any ToolExecutor)? { executors[name] }

    fileprivate func messages(addingRuntimeContextTo messages: [ChatMessage], context: ToolContext) async throws -> [ChatMessage] {
        var live: [ChatMessage] = []
        for descriptor in descriptors {
            if let source = executors[descriptor.name] as? any ToolRuntimeContextProviding {
                live.append(.init(role: .system, text: try await source.runtimeContext(for: context)))
            }
        }
        var result = messages
        result.insert(contentsOf: live, at: result.firstIndex { $0.role != .system } ?? result.endIndex)
        return result
    }
}

/// Implemented by trusted host executors, never sourced from conversation text
/// or remote tool output. Reports current capabilities without granting access.
public protocol ToolRuntimeContextProviding: Sendable {
    func runtimeContext(for context: ToolContext) async throws -> String
}

public protocol ToolLoopTransactionHook: Sendable {
    func persist(step: Int, calls: [NormalizedToolCall], results: [NormalizedToolResult], context: ToolContext) async throws
}

public struct NoopToolLoopTransactionHook: ToolLoopTransactionHook {
    public init() {}
    public func persist(step: Int, calls: [NormalizedToolCall], results: [NormalizedToolResult], context: ToolContext) async throws {}
}

/// The consumer must join host-tool cleanup before releasing an agent lane.
public struct ToolLoopRun: Sendable {
    public let events: AsyncThrowingStream<InferenceEvent, Error>
    fileprivate let task: Task<Result<Void, any Error>, Never>
    public func finish() async { _ = await task.value }
    @discardableResult public func cancelAndWait() async -> ToolRemoteOutcomeUnknown? {
        task.cancel()
        guard case .failure(let error) = await task.value else { return nil }
        return error as? ToolRemoteOutcomeUnknown
    }
}

public actor ToolLoop {
    public static let maximumSteps = 8
    private let provider: any AIProvider
    private let catalog: ToolCatalog
    private let transactionHook: any ToolLoopTransactionHook
    private let additionalTools: [any ToolExecutor]

    public init(provider: any AIProvider, catalog: ToolCatalog, transactionHook: any ToolLoopTransactionHook = NoopToolLoopTransactionHook(), additionalTools: [any ToolExecutor] = []) {
        self.provider = provider; self.catalog = catalog; self.transactionHook = transactionHook
        self.additionalTools = additionalTools
    }

    public func run(_ request: InferenceRequest, context: ToolContext) -> AsyncThrowingStream<InferenceEvent, Error> {
        start(request, context: context).events
    }

    public func start(_ request: InferenceRequest, context: ToolContext,
                      onEvent: (@Sendable (InferenceEvent) async throws -> Void)? = nil) -> ToolLoopRun {
        start(request, context: context, providerHandoff: { try $0() }, onEvent: onEvent)
    }

    public func start(_ request: InferenceRequest, context: ToolContext,
                      providerHandoff: @escaping ProviderHandoffFence,
                      onEvent: (@Sendable (InferenceEvent) async throws -> Void)? = nil) -> ToolLoopRun {
        let (events, continuation) = AsyncThrowingStream<InferenceEvent, Error>.makeStream()
        let sink = ToolLoopEventSink(continuation: continuation, onEvent: onEvent)
        let task = Task<Result<Void, any Error>, Never> { [self] in
            do {
                try await execute(request, context: context, providerHandoff: providerHandoff, continuation: sink)
                continuation.finish()
                return .success(())
            } catch {
                continuation.finish(throwing: error)
                return .failure(error)
            }
        }
        continuation.onTermination = { @Sendable _ in task.cancel() }
        return .init(events: events, task: task)
    }

    private func execute(_ initial: InferenceRequest, context: ToolContext, providerHandoff: @escaping ProviderHandoffFence,
                         continuation: ToolLoopEventSink) async throws {
        var snapshot = try await catalog.snapshot(for: context, additionalTools: additionalTools)
        if let interactive = provider as? any InteractiveToolProvider {
            guard initial.terminalTool == nil else { throw ProviderError.invalidResponse }
            try await executeInteractive(interactive, initial: initial, snapshot: snapshot, context: context,
                                         providerHandoff: providerHandoff, continuation: continuation)
            return
        }
        if let name = initial.terminalTool {
            guard let executor = snapshot.executor(named: name) else { throw ToolLoopError.unknownTool(name) }
            snapshot = .init(executors: [name: executor])
        }
        var exchanges = initial.toolExchanges
        var seen = Set<ToolCallID>()
        var usageBeforeStep = Usage()

        for step in 1...Self.maximumSteps {
            try Task.checkCancellation()
            let messages = try await snapshot.messages(addingRuntimeContextTo: initial.messages, context: context)
            let request = InferenceRequest(conversationID: initial.conversationID, modelID: initial.modelID,
                messages: messages, tools: snapshot.descriptors, toolExchanges: exchanges,
                attachmentsByMessageID: initial.attachmentsByMessageID, reasoningEffort: initial.reasoningEffort,
                terminalTool: initial.terminalTool)
            var calls: [NormalizedToolCall] = []
            var assistantText = ""
            var assistantReasoning = ""
            var pending = Set<ToolCallID>()
            var completion = InferenceResponseCompletion(allowsToolCalls: true)
            var stepUsage = Usage()
            var stream: AsyncThrowingStream<InferenceEvent, any Error>?
            try providerHandoff { stream = provider.stream(request) }
            guard let stream else { throw CancellationError() }
            for try await event in stream {
                try Task.checkCancellation()
                try completion.consume(event)
                if case .toolCallStarted(let id, _) = event {
                    guard !seen.contains(id), pending.insert(id).inserted else { throw ToolLoopError.duplicateCallID(id) }
                }
                if case .toolCallArgumentsDelta(let id, _) = event, !pending.contains(id) { throw ToolLoopError.malformedArguments(id) }
                if case .toolCallCompleted(let call) = event {
                    guard pending.remove(call.id) != nil else {
                        if seen.contains(call.id) { throw ToolLoopError.duplicateCallID(call.id) }
                        throw ToolLoopError.malformedArguments(call.id)
                    }
                    guard seen.insert(call.id).inserted else { throw ToolLoopError.duplicateCallID(call.id) }
                    calls.append(call)
                }
                if case .textDelta(let text) = event { assistantText += text }
                if provider.descriptor.id == "ollama", case .reasoningDelta(let reasoning) = event {
                    assistantReasoning += reasoning
                }
                if case .completed = event {
                    if let unfinished = pending.first { throw ToolLoopError.malformedArguments(unfinished) }
                    try completion.finish(hasToolCalls: !calls.isEmpty)
                }
                if case .usage(let usage) = event {
                    stepUsage.mergeCumulative(usage)
                    try await continuation.yield(.usage(usageBeforeStep.addingRequest(stepUsage)))
                } else {
                    try await continuation.yield(event)
                }
            }
            try Task.checkCancellation()
            if let unfinished = pending.first { throw ToolLoopError.malformedArguments(unfinished) }
            // Never execute a collected call on EOF alone, token-limit/cancelled
            // completion, a contradictory stop, or a late transport error.
            try completion.finish(hasToolCalls: !calls.isEmpty)
            usageBeforeStep = usageBeforeStep.addingRequest(stepUsage)
            if let required = initial.terminalTool {
                guard calls.count == 1, calls.first?.name == required else { throw ProviderError.invalidResponse }
            }
            guard !calls.isEmpty else { return }
            guard step < Self.maximumSteps else { throw ToolLoopError.toolStepLimit(maximum: Self.maximumSteps) }

            let work = try calls.map { call -> (NormalizedToolCall, any ToolExecutor) in
                guard let executor = snapshot.executor(named: call.name) else { throw ToolLoopError.unknownTool(call.name) }
                try validate(arguments: call.argumentsJSON, schema: executor.descriptor.inputSchema, callID: call.id)
                return (call, executor)
            }
            let allParallelSafe = work.allSatisfy { $0.1.descriptor.parallelSafe }
            let results = try await (allParallelSafe ? executeParallel(work, context: context) : executeSequential(work, step: step, context: context, continuation: continuation))
            try Task.checkCancellation()
            try await transactionHook.persist(step: step, calls: calls, results: results, context: context)
            for result in results { try await continuation.yield(.toolResult(result)) }
            if initial.terminalTool != nil { return }
            exchanges.append(ToolExchange(assistantText: assistantText, assistantReasoning: assistantReasoning,
                                          calls: calls, results: results))
        }
    }

    private func executeInteractive(_ provider: any InteractiveToolProvider, initial: InferenceRequest,
                                    snapshot: ToolCatalogSnapshot, context: ToolContext,
                                    providerHandoff: @escaping ProviderHandoffFence,
                                    continuation: ToolLoopEventSink) async throws {
        let messages = try await snapshot.messages(addingRuntimeContextTo: initial.messages, context: context)
        let request = InferenceRequest(conversationID: initial.conversationID, modelID: initial.modelID,
            messages: messages, tools: snapshot.descriptors, toolExchanges: initial.toolExchanges,
            attachmentsByMessageID: initial.attachmentsByMessageID, reasoningEffort: initial.reasoningEffort)
        let calls = InteractiveCallLedger()
        var completion = InferenceResponseCompletion()
        do {
            let executeTool: @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult = { [self] call in
                try Task.checkCancellation()
                let step = try await calls.claim(call.id)
                do {
                    let result = try await executeInteractiveCall(call, step: step, snapshot: snapshot, context: context, continuation: continuation)
                    await calls.finishCall()
                    return result
                } catch {
                    await calls.finishCall(suspend: error is ToolTurnSuspension, outcomeUnknown: error as? ToolRemoteOutcomeUnknown)
                    if error is ToolTurnSuspension { continuation.finish(throwing: error) }
                    throw error
                }
            }
            var stream: AsyncThrowingStream<InferenceEvent, any Error>?
            try providerHandoff { stream = provider.stream(request, executeTool: executeTool) }
            guard let stream else { throw CancellationError() }
            for try await event in stream {
                try Task.checkCancellation()
                try completion.consume(event)
                if case .completed = event {
                    // Seal before acknowledging stop, not only at EOF. A provider
                    // must finish every owned callback before reporting completion.
                    try await calls.sealCompletion()
                }
                try await continuation.yield(event)
            }
            await calls.closeAndWait()
            if let unknown = await calls.unknownOutcome { throw unknown }
            try Task.checkCancellation()
            try completion.finish()
        } catch {
            await calls.closeAndWait()
            if let unknown = await calls.unknownOutcome { throw unknown }
            throw error
        }
    }

    private func executeInteractiveCall(_ call: NormalizedToolCall, step: Int, snapshot: ToolCatalogSnapshot,
                                        context: ToolContext,
                                        continuation: ToolLoopEventSink) async throws -> NormalizedToolResult {
        guard let executor = snapshot.executor(named: call.name) else { throw ToolLoopError.unknownTool(call.name) }
        try validate(arguments: call.argumentsJSON, schema: executor.descriptor.inputSchema, callID: call.id)
        try await continuation.yield(.toolCallStarted(id: call.id, name: call.name))
        try await continuation.yield(.toolCallCompleted(call))
        let result: NormalizedToolResult
        do { result = try await executor.execute(call, context: context) }
        catch let pause as ToolTurnSuspension {
            guard pause.result.callID == call.id else { throw ToolLoopError.resultCallIDMismatch(expected: call.id, actual: pause.result.callID) }
            try await suspend(pause, step: step, calls: [call], results: [pause.result], context: context, continuation: continuation)
        }
        try Task.checkCancellation()
        guard result.callID == call.id else { throw ToolLoopError.resultCallIDMismatch(expected: call.id, actual: result.callID) }
        try await transactionHook.persist(step: step, calls: [call], results: [result], context: context)
        try await continuation.yield(.toolResult(result))
        return result
    }

    private func executeSequential(_ work: [(NormalizedToolCall, any ToolExecutor)], step: Int, context: ToolContext,
                                   continuation: ToolLoopEventSink) async throws -> [NormalizedToolResult] {
        var results: [NormalizedToolResult] = []
        for (call, executor) in work {
            try Task.checkCancellation()
            let result: NormalizedToolResult
            do { result = try await executor.execute(call, context: context) }
            catch let pause as ToolTurnSuspension {
                guard pause.result.callID == call.id else { throw ToolLoopError.resultCallIDMismatch(expected: call.id, actual: pause.result.callID) }
                results.append(pause.result)
                try await suspend(pause, step: step, calls: work.prefix(results.count).map(\.0), results: results,
                                  context: context, continuation: continuation)
            }
            guard result.callID == call.id else { throw ToolLoopError.resultCallIDMismatch(expected: call.id, actual: result.callID) }
            results.append(result)
        }
        return results
    }

    private func suspend(_ pause: ToolTurnSuspension, step: Int, calls: [NormalizedToolCall], results: [NormalizedToolResult],
                         context: ToolContext, continuation: ToolLoopEventSink) async throws -> Never {
        do { try await transactionHook.persist(step: step, calls: calls, results: results, context: context) }
        catch {
            for result in results.dropLast() { try await continuation.yield(.toolResult(result)) }
            let failed = NormalizedToolResult(callID: pause.result.callID,
                content: [.text("Question saved, but its tool execution record could not be saved. The turn is paused. \(error.localizedDescription)")], isError: true)
            try await continuation.yield(.toolResult(failed))
            throw ToolTurnSuspension(result: failed)
        }
        for result in results { try await continuation.yield(.toolResult(result)) }
        throw pause
    }

    private func executeParallel(_ work: [(NormalizedToolCall, any ToolExecutor)], context: ToolContext) async throws -> [NormalizedToolResult] {
        try await withThrowingTaskGroup(of: (Int, NormalizedToolResult).self) { group in
            for (index, pair) in work.enumerated() {
                group.addTask {
                    let result = try await pair.1.execute(pair.0, context: context)
                    guard result.callID == pair.0.id else { throw ToolLoopError.resultCallIDMismatch(expected: pair.0.id, actual: result.callID) }
                    return (index, result)
                }
            }
            var ordered: [(Int, NormalizedToolResult)] = []
            for try await value in group { ordered.append(value) }
            return ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func validate(arguments data: Data, schema schemaData: Data, callID: ToolCallID) throws {
        let arguments: [String: Any]
        do { guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ToolLoopError.malformedArguments(callID) }; arguments = value }
        catch is ToolLoopError { throw ToolLoopError.malformedArguments(callID) }
        catch { throw ToolLoopError.malformedArguments(callID) }
        guard let schema = try? JSONSerialization.jsonObject(with: schemaData) as? [String: Any] else { throw ToolLoopError.schemaMismatch(callID: callID, detail: "descriptor schema is invalid") }
        if let type = schema["type"] as? String, type != "object" { throw ToolLoopError.schemaMismatch(callID: callID, detail: "root schema must be object") }
        let required = schema["required"] as? [String] ?? []
        for key in required where arguments[key] == nil { throw ToolLoopError.schemaMismatch(callID: callID, detail: "missing required property '\(key)'") }
        let properties = schema["properties"] as? [String: Any] ?? [:]
        if schema["additionalProperties"] as? Bool == false, let unknown = arguments.keys.first(where: { properties[$0] == nil }) { throw ToolLoopError.schemaMismatch(callID: callID, detail: "unknown property '\(unknown)'") }
        for (key, value) in arguments {
            guard let property = properties[key] as? [String: Any], let type = property["type"] as? String else { continue }
            guard matches(value, type: type) else { throw ToolLoopError.schemaMismatch(callID: callID, detail: "property '\(key)' must be \(type)") }
        }
    }

    private func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "string": return value is String
        case "boolean": return value is Bool
        case "integer": return (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.rounded() == $0.doubleValue } ?? false
        case "number": return (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() } ?? false
        case "object": return value is [String: Any]
        case "array": return value is [Any]
        case "null": return value is NSNull
        default: return false
        }
    }
}

private actor InteractiveCallLedger {
    private var seen = Set<ToolCallID>()
    private var active = 0
    private var closed = false
    private(set) var unknownOutcome: ToolRemoteOutcomeUnknown?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func claim(_ id: ToolCallID) throws -> Int {
        guard !closed else { throw CancellationError() }
        guard seen.insert(id).inserted else { throw ToolLoopError.duplicateCallID(id) }
        guard seen.count < ToolLoop.maximumSteps else { throw ToolLoopError.toolStepLimit(maximum: ToolLoop.maximumSteps) }
        active += 1
        return seen.count
    }
    func finishCall(suspend: Bool = false, outcomeUnknown: ToolRemoteOutcomeUnknown? = nil) {
        if suspend { closed = true }
        if let outcomeUnknown {
            unknownOutcome = .init(finalStateUnsaved: (unknownOutcome?.finalStateUnsaved ?? false) || outcomeUnknown.finalStateUnsaved)
        }
        active -= 1
        if active == 0 {
            let pending = waiters; waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }
    func sealCompletion() throws {
        closed = true
        guard active == 0 else { throw ProviderError.invalidResponse }
    }
    func closeAndWait() async {
        closed = true
        guard active != 0 else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

/// Production consumers acknowledge each event before its causally dependent
/// tool runs. Merely buffering an AsyncStream event does not provide that order.
private struct ToolLoopEventSink: Sendable {
    let continuation: AsyncThrowingStream<InferenceEvent, Error>.Continuation
    let onEvent: (@Sendable (InferenceEvent) async throws -> Void)?
    func yield(_ event: InferenceEvent) async throws {
        try Task.checkCancellation()
        try await onEvent?(event)
        try Task.checkCancellation()
        continuation.yield(event)
    }
    func finish(throwing error: any Error) { continuation.finish(throwing: error) }
}
