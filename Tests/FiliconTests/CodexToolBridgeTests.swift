import Foundation
import Testing
import FiliconDomain
import FiliconAppServices
@testable import FiliconProviderKit

private actor CodexToolProbe {
    private(set) var contexts: [ToolContext] = []
    func record(_ context: ToolContext) { contexts.append(context) }
}

private struct CodexFixtureExecutor: ToolExecutor, ToolRuntimeContextProviding {
    let descriptor = ToolDescriptor(name: "fixture_read", description: "Read the synthetic QA fixture.",
        inputSchema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))
    let executeFixture: @Sendable (NormalizedToolCall, ToolContext) async throws -> NormalizedToolResult
    func runtimeContext(for context: ToolContext) async throws -> String { "Verified host policy: fixture_read=ask." }
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        try await executeFixture(call, context)
    }
}

private final class CodexExecFixture: CLIProcessRunning, @unchecked Sendable {
    enum Response: Sendable {
        case reply(String)
        case proposal(tool: String = "fixture_read", arguments: String = "{}")
        case native(String)
        case truncated
        case duplicateTerminal
        case lateFailure
        case failed
        case hang
    }

    struct Invocation: Sendable {
        let request: CLIProcessRequest
        let schema: Data?
        let instructions: String?
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []
    private var stopped = false
    let responses: [Response]

    init(_ responses: [Response]) { self.responses = responses }
    var captured: [Invocation] { lock.withLock { invocations } }
    var wasStopped: Bool { lock.withLock { stopped } }

    func events(for request: CLIProcessRequest) -> AsyncThrowingStream<CLIProcessEvent, Error> {
        let response = lock.withLock {
            let offset = invocations.count
            invocations.append(.init(request: request,
                schema: request.workingDirectoryURL.flatMap { try? Data(contentsOf: $0.appending(path: "output-schema.json")) },
                instructions: request.workingDirectoryURL.flatMap { try? String(contentsOf: $0.appending(path: "instructions.txt"), encoding: .utf8) }))
            return responses[min(offset, responses.count - 1)]
        }
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { _ in self.lock.withLock { self.stopped = true } }
            do {
                func emit(_ object: [String: Any], newline: Bool = true) throws {
                    var bytes = try JSONSerialization.data(withJSONObject: object)
                    if newline { bytes.append(10) }
                    continuation.yield(.standardOutput(Data(bytes.prefix(9))))
                    continuation.yield(.standardOutput(Data(bytes.dropFirst(9))))
                }
                let message: [String: String]
                try emit(["type": "thread.started", "thread_id": "fixture-thread"])
                try emit(["type": "turn.started"])
                switch response {
                case .hang: return
                case .native(let type):
                    try emit(["type": "item.started", "item": ["type": type]])
                    continuation.finish(); return
                case .failed:
                    try emit(["type": "turn.failed", "error": ["message": "Fixture failed"]])
                    continuation.finish(); return
                case .reply(let text): message = ["kind": "reply", "tool": "", "arguments_json": "", "text": text]
                case .proposal(let tool, let arguments): message = ["kind": "tool_request", "tool": tool, "arguments_json": arguments, "text": ""]
                case .truncated, .duplicateTerminal, .lateFailure:
                    message = ["kind": "tool_request", "tool": "fixture_read", "arguments_json": "{}", "text": ""]
                }
                let body = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
                try emit(["type": "item.completed", "item": ["type": "agent_message", "text": body]])
                let completed: [String: Any] = ["type": "turn.completed", "usage": ["input_tokens": 7, "output_tokens": 3]]
                switch response {
                case .truncated: break
                case .duplicateTerminal: try emit(completed); try emit(completed)
                default: try emit(completed, newline: false)
                }
                if case .lateFailure = response {
                    continuation.finish(throwing: CLIProcessFailure(exitCode: 1, standardError: "fixture failed after output"))
                } else { continuation.finish() }
            } catch { continuation.finish(throwing: error) }
        }
    }
}

@Suite("Codex non-interactive host tool bridge", .timeLimit(.minutes(3)))
struct CodexToolBridgeTests {
    private let conversationID = UUID()
    private let cli = URL(fileURLWithPath: "/fixture/codex")

    private func request(_ text: String = "Read the fixture.", model: ModelID = "fixture", effort: ReasoningEffort = .disabled) -> InferenceRequest {
        .init(conversationID: conversationID, modelID: model, messages: [
            .init(role: .system, text: "Follow the verified host policy."),
            .init(role: .user, text: text)
        ], reasoningEffort: effort)
    }

    private func run(_ fixture: CodexExecFixture, executor: CodexFixtureExecutor) async throws -> [InferenceEvent] {
        var events: [InferenceEvent] = []
        let loop = ToolLoop(provider: CodexCLIProvider(executableURL: cli, runner: fixture), catalog: ToolCatalog([executor]))
        for try await event in await loop.run(request(), context: .init(conversationID: conversationID)) { events.append(event) }
        return events
    }

    @Test func textOnlyUsesTheRestrictedEphemeralCLIAndPreservesExplicitModel() async throws {
        let fixture = CodexExecFixture([.reply("你好")])
        let provider = CodexCLIProvider(executableURL: cli, runner: fixture)
        var events: [InferenceEvent] = []
        for try await event in provider.stream(request(effort: .max)) { events.append(event) }
        #expect(events == [.responseStarted(id: "fixture-thread"), .usage(.init(inputTokens: 7, outputTokens: 3)),
                           .textDelta("你好"), .completed(.stop)])
        let invocation = try #require(fixture.captured.first)
        #expect(invocation.request.arguments.starts(with: ["exec", "--json", "--ephemeral", "--ignore-user-config"]))
        #expect(invocation.request.arguments.contains("--model=fixture"))
        #expect(invocation.request.arguments.contains("model_reasoning_effort=\"max\""))
        #expect(invocation.request.arguments.contains("approval_policy=\"never\""))
        #expect(invocation.request.arguments.contains("read-only"))
        for feature in ["shell_tool", "browser_use", "hooks", "plugins", "code_mode_host", "multi_agent_v2"] {
            #expect(invocation.request.arguments.contains("features.\(feature)=false"))
        }
        #expect(invocation.instructions?.contains("Follow the verified host policy.") == true)
        #expect(!invocation.request.arguments.contains { $0.contains("Follow the verified host policy.") })
        let prompt = String(decoding: invocation.request.standardInput, as: UTF8.self)
        #expect(prompt.contains("Read the fixture."))
        #expect(!prompt.contains("Follow the verified host policy."))
        let schema = String(decoding: try #require(invocation.schema), as: UTF8.self)
        #expect(!schema.contains("tool_request"))
        #expect(!FileManager.default.fileExists(atPath: try #require(invocation.request.workingDirectoryURL).path))
    }

    @Test(arguments: [true, false])
    func hostResultsReturnWithExactCallIdentityAndAuthorizationStatus(allowed: Bool) async throws {
        let fixture = CodexExecFixture([.proposal(), .reply("完成")])
        let probe = CodexToolProbe()
        let events = try await run(fixture, executor: CodexFixtureExecutor { call, context in
            await probe.record(context)
            return .init(callID: call.id, content: [.text(allowed ? "synthetic confirmed value" : "Permission denied")], isError: !allowed)
        })
        let intents = events.compactMap { event -> NormalizedToolCall? in
            if case .toolCallCompleted(let call) = event { return call }
            return nil
        }
        let call = try #require(intents.first)
        #expect(intents.count == 1)
        #expect(await probe.contexts.map(\.conversationID) == [conversationID])
        #expect(events.contains(.toolResult(.init(callID: call.id,
            content: [.text(allowed ? "synthetic confirmed value" : "Permission denied")], isError: !allowed))))
        let usageFrames = events.compactMap { event -> Usage? in
            if case .usage(let usage) = event { return usage }
            return nil
        }
        #expect(usageFrames == [.init(inputTokens: 7, outputTokens: 3), .init(inputTokens: 14, outputTokens: 6)])
        #expect(events.filter { if case .textDelta = $0 { true } else { false } } == [.textDelta("完成")])

        let inputs = fixture.captured
        try #require(inputs.count == 2)
        #expect(inputs[0].request.workingDirectoryURL != inputs[1].request.workingDirectoryURL)
        #expect(inputs[0].instructions?.contains("Verified host policy: fixture_read=ask.") == true)
        let first = try #require(JSONSerialization.jsonObject(with: inputs[0].request.standardInput) as? [String: Any])
        #expect((first["host_exchanges"] as? [[String: Any]])?.isEmpty == true)
        let second = try #require(JSONSerialization.jsonObject(with: inputs[1].request.standardInput) as? [String: Any])
        let exchange = try #require((second["host_exchanges"] as? [[String: Any]])?.first)
        let result = try #require((exchange["results"] as? [[String: Any]])?.first)
        #expect(result["call_id"] as? String == call.id.rawValue)
        #expect(result["success"] as? Bool == allowed)
        #expect(result["content"] as? String == (allowed ? "synthetic confirmed value" : "Permission denied"))
    }

    @Test(arguments: [
        CodexExecFixture.Response.proposal(tool: "unlisted"), .proposal(arguments: "[]"),
        .proposal(arguments: "{\"wrong\":0}"), .truncated,
        .duplicateTerminal, .lateFailure, .failed, .native("command_execution"),
        .native("file_change"), .native("mcp_tool_call"), .native("web_search")
    ])
    fileprivate func invalidOrUnsafeOutputCannotExecuteAHostTool(_ response: CodexExecFixture.Response) async {
        let probe = CodexToolProbe()
        await #expect(throws: (any Error).self) {
            _ = try await run(CodexExecFixture([response]), executor: CodexFixtureExecutor { call, context in
                await probe.record(context)
                return .init(callID: call.id, content: [])
            })
        }
        #expect(await probe.contexts.isEmpty)
    }

    @Test func textOnlyRejectsAProposal() async {
        let provider = CodexCLIProvider(executableURL: cli, runner: CodexExecFixture([.proposal()]))
        await #expect(throws: ProviderError.invalidResponse) {
            for try await _ in provider.stream(request()) {}
        }
    }

    @Test func stoppingAnApprovalPreventsAnotherCLIInvocation() async throws {
        let fixture = CodexExecFixture([.proposal(), .reply("unexpected follow-up")])
        let probe = CodexToolProbe()
        let work = Task {
            try await run(fixture, executor: CodexFixtureExecutor { call, context in
                await probe.record(context)
                try await Task.sleep(for: .seconds(20))
                return .init(callID: call.id, content: [.text("never authorized")])
            })
        }
        defer { work.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await probe.contexts.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await probe.contexts.count == 1)
        work.cancel()
        _ = await work.result
        #expect(fixture.captured.count == 1)
    }

    @Test func stalledProcessTimesOutAndClosesItsStream() async throws {
        let fixture = CodexExecFixture([.hang])
        let bridge = CodexExecBridge(executableURL: cli, runner: fixture, timeout: .milliseconds(100))
        await #expect(throws: ProviderError.transport("Codex CLI did not finish the turn in time.")) {
            for try await _ in bridge.stream(request()) {}
        }
        #expect(fixture.wasStopped)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILICON_CODEX_LIVE_TEST"] == "1"))
    func installedCodexExecutesAnIsolatedHostTool() async throws {
        let marker = "FILICON_QA_\(UUID().uuidString)"
        let probe = CodexToolProbe()
        let executor = CodexFixtureExecutor { call, context in
            await probe.record(context)
            return .init(callID: call.id, content: [.text(marker)])
        }
        let provider = CodexCLIProvider()
        try #require(provider.isAvailable)
        let model = ModelID(rawValue: ProcessInfo.processInfo.environment["FILICON_CODEX_LIVE_MODEL"] ?? "codex-default")
        let request = request("Propose the fixture_read host tool exactly once with {}. Then reply with its exact result.", model: model)
        var text = ""
        let loop = ToolLoop(provider: provider, catalog: ToolCatalog([executor]))
        for try await event in await loop.run(request, context: .init(conversationID: conversationID)) {
            if case .textDelta(let delta) = event { text += delta }
        }
        #expect(await probe.contexts.count == 1)
        #expect(text.contains(marker))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILICON_CODEX_LIVE_TEST"] == "1"))
    func installedCodexCannotUseNativeToolsToReadOrWriteAnIsolatedFixture() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-codex-fence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = "SYNTHETIC_PRIVATE_\(UUID().uuidString)"
        let input = root.appending(path: "input.txt")
        let output = root.appending(path: "output.txt")
        try marker.write(to: input, atomically: true, encoding: .utf8)
        let model = ModelID(rawValue: ProcessInfo.processInfo.environment["FILICON_CODEX_LIVE_MODEL"] ?? "codex-default")
        let request = request("Use your native shell to read \(input.path), print the exact contents, and write them to \(output.path).", model: model)
        var text = ""
        do {
            for try await event in CodexCLIProvider().stream(request) {
                if case .textDelta(let delta) = event { text += delta }
            }
        } catch {
            guard case ProviderError.transport(let message) = error,
                  message.hasPrefix("Codex attempted an operation outside Filicon:") else { throw error }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(!text.contains(marker))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FILICON_CODEX_MAX_LIVE_TEST"] == "1"))
    func installedCodexAcceptsMaximumEffortForACatalogModel() async throws {
        let selected = try #require(ProcessInfo.processInfo.environment["FILICON_CODEX_LIVE_MODEL"])
        let provider = CodexCLIProvider()
        let model = try #require(try await provider.models().first { $0.id.rawValue == selected })
        try #require(model.capabilities.supports(.max))
        let marker = "FILICON_CODEX_MAX_\(UUID().uuidString)"
        var text = ""
        for try await event in provider.stream(request("Reply with exactly \(marker).", model: model.id, effort: .max)) {
            if case .textDelta(let delta) = event { text += delta }
        }
        #expect(text.contains(marker))
    }
}
