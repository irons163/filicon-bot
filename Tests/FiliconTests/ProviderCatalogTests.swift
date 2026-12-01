import Foundation
import Testing
@testable import FiliconDomain
@testable import FiliconProviderKit

private final class CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, String, Data))?
    nonisolated(unsafe) static var responseURL: URL?
    nonisolated(unsafe) static var finishesLoading = true
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let result = try Self.handler?(request) ?? { throw URLError(.badServerResponse) }()
            let response = HTTPURLResponse(url: Self.responseURL ?? request.url!, statusCode: result.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": result.1])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.2)
            if Self.finishesLoading { client?.urlProtocolDidFinishLoading(self) }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private func catalogSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [CatalogURLProtocol.self]
    return URLSession(configuration: configuration)
}

private func requestBody(_ request: URLRequest) throws -> [String: Any] {
    let data: Data
    if let body = request.httpBody { data = body }
    else if let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }; var value = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; value.append(buffer, count: count) }; data = value
    } else { throw ProviderError.invalidResponse }
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func drain(_ provider: any AIProvider, request: InferenceRequest) async throws {
    for try await _ in provider.stream(request) {}
}

private actor SuspendedCredential {
    private let suspendAt: Int
    private(set) var calls = 0
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    init(suspendAt: Int) { self.suspendAt = suspendAt }
    func value() async -> String {
        calls += 1
        if calls == suspendAt {
            entered = true
            await withCheckedContinuation { waiter = $0 }
        }
        return "test-only-key"
    }
    func release() { waiter?.resume(); waiter = nil }
}

@Suite(.serialized)
struct ProviderCatalogTests {
    @Test func chatGPTPlanUsesTheAuthorizedCatalogAndStatelessResponses() async throws {
        CatalogURLProtocol.handler = { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-plan-token")
            if request.httpMethod == "GET" {
                #expect(request.url?.absoluteString == "https://api.openai.com/v1/models")
                return (200, "application/json", Data(#"""
                    {"models":[
                      {"slug":"chosen-z","display_name":"Plan model Z","visibility":"list","input_modalities":["text","image"],"supported_reasoning_levels":[{"effort":"high"}]},
                      {"slug":"hidden-model","display_name":"Hidden","visibility":"hide"},
                      {"slug":"chosen-a","display_name":"Plan model A","visibility":"list","supports_tools":false}
                    ]}
                    """#.utf8))
            }
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
            let body = try requestBody(request)
            #expect(body["model"] as? String == "chosen-z")
            #expect(body["store"] as? Bool == false)
            #expect(body["stream"] as? Bool == true)
            #expect(body["tools"] == nil && body["previous_response_id"] == nil)
            let rows = try #require(body["input"] as? [[String: Any]])
            #expect(rows.map { $0["role"] as? String } == ["developer", "developer", "user", nil, nil])
            #expect(rows[0]["type"] as? String == "additional_tools")
            #expect((rows[0]["tools"] as? [[String: Any]])?.first?["name"] as? String == "fixture_read")
            #expect(rows[3]["call_id"] as? String == "call_plan_fixture")
            #expect(rows[4]["output"] as? String == "synthetic file contents")
            let response = """
                data: {"type":"response.output_text.delta","delta":"partial "}

                data: {"type":"response.output_text.delta","delta":"reply"}

                data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":11,"output_tokens":2}}}


                """
            return (200, "text/event-stream", Data(response.utf8))
        }
        let provider = ChatGPTPlanProvider(credential: { "synthetic-plan-token" }, session: catalogSession())
        let catalog = await provider.modelCatalog(forceRefresh: true)
        #expect(catalog.source == .dynamic)
        #expect(catalog.models.map(\.id.rawValue) == ["chosen-z", "chosen-a"])
        #expect(catalog.models.first?.displayName == "Plan model Z")
        #expect(catalog.models.first?.capabilities.inputModalities.contains(.document) == true)
        #expect(await provider.supportsToolCalling(for: "chosen-z"))
        #expect(await !provider.supportsToolCalling(for: "chosen-a"))
        let call = try NormalizedToolCall(id: "call_plan_fixture", name: "fixture_read", argumentsJSON: Data("{}".utf8))
        let request = InferenceRequest(conversationID: UUID(), modelID: "chosen-z", messages: [
            .init(role: .system, text: "Synthetic instructions"), .init(role: .user, text: "Read the fixture")
        ], tools: [.init(name: "fixture_read")], toolExchanges: [.init(calls: [call], results: [
            .init(callID: call.id, content: [.text("synthetic file contents")])
        ])], reasoningEffort: .high)
        var deltas: [String] = []
        for try await event in provider.stream(request) {
            if case .textDelta(let delta) = event { deltas.append(delta) }
        }
        #expect(deltas == ["partial ", "reply"])
    }

    @Test func chatGPTPlanCannotSendAnUnlistedModelOrInheritAnotherProvidersCatalog() async throws {
        let posts = LockedCounter()
        CatalogURLProtocol.handler = { request in
            if request.httpMethod == "POST" { posts.increment() }
            let token = request.value(forHTTPHeaderField: "Authorization")
            let payload = token == "Bearer synthetic-one" ? #"{"models":[{"slug":"one","visibility":"list"}]}"#
                : #"{"models":[{"slug":"two","visibility":"list"}]}"#
            return (200, "application/json", Data(payload.utf8))
        }
        let first = ChatGPTPlanProvider(credential: { "synthetic-one" }, session: catalogSession())
        let second = ChatGPTPlanProvider(credential: { "synthetic-two" }, session: catalogSession())
        #expect(await first.modelCatalog(forceRefresh: true).models.map(\.id.rawValue) == ["one"])
        #expect(await second.modelCatalog(forceRefresh: true).models.map(\.id.rawValue) == ["two"])
        await #expect(throws: ProviderError.modelUnavailable("one")) {
            try await drain(second, request: .init(conversationID: UUID(), modelID: "one", messages: []))
        }
        #expect(posts.value == 0)
    }

    @Test func cancelledCatalogDoesNotSendWhenCredentialReturnsLate() async throws {
        let gate = SuspendedCredential(suspendAt: 1), requests = LockedCounter()
        CatalogURLProtocol.handler = { _ in
            requests.increment()
            return (200, "application/json", Data(#"{"data":[{"id":"gpt-4.1-mini"}]}"#.utf8))
        }
        let provider = OpenAIProvider(credential: { await gate.value() }, session: catalogSession())
        let task = Task { await provider.modelCatalog(forceRefresh: true) }
        for _ in 0..<200 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.entered)
        task.cancel()
        await gate.release()
        let snapshot = await task.value
        #expect(snapshot.isStale)
        #expect(requests.value == 0)
    }

    @Test func cancelledInferenceDoesNotSendWhenCredentialReturnsLate() async throws {
        let gate = SuspendedCredential(suspendAt: 2), posts = LockedCounter()
        CatalogURLProtocol.handler = { request in
            if request.httpMethod == "GET" {
                return (200, "application/json", Data(#"{"data":[{"id":"gpt-4.1-mini"}]}"#.utf8))
            }
            posts.increment()
            return (200, "text/event-stream", Data("data: {\"type\":\"response.completed\",\"response\":{}}\n\n".utf8))
        }
        let provider = OpenAIProvider(credential: { await gate.value() }, session: catalogSession())
        let task = Task {
            try await drain(provider, request: .init(conversationID: UUID(), modelID: "gpt-4.1-mini", messages: []))
        }
        for _ in 0..<200 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.entered)
        task.cancel()
        await gate.release()
        _ = await task.result
        #expect(posts.value == 0)
    }

    @Test func documentedOpenAIModelsExposeTheirMaximumEffortAndModalities() async throws {
        let ids = ["gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
                   "gpt-6-astra", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-sol", "gpt-6-luna"]
        let transcriptionIDs = ["gpt-transcribe", "gpt-4o-mini-transcribe-2025-12-15", "gpt-4o-transcribe-diarize"]
        let catalogIDs = ids + ["gpt-6-unknown"] + transcriptionIDs
        let fixture = try JSONSerialization.data(withJSONObject: ["data": catalogIDs.map { ["id": $0] }])
        CatalogURLProtocol.handler = { _ in (200, "application/json", fixture) }
        let provider = OpenAIProvider(credential: { "key" }, session: catalogSession())
        let snapshot = await provider.modelCatalog(forceRefresh: true)
        #expect(snapshot.source == .dynamic)
        #expect(!snapshot.models.contains { transcriptionIDs.contains($0.id.rawValue) })
        for id in ids {
            let model = try #require(snapshot.models.first { $0.id.rawValue == id })
            #expect(model.capabilities.reasoningEfforts == [.disabled, .low, .medium, .high, .xhigh, .max])
            #expect(model.capabilities.inputModalities == [.text, .image, .document, .tools])
        }
        let unknown = try #require(snapshot.models.first { $0.id.rawValue == "gpt-6-unknown" })
        #expect(unknown.capabilities == .safeTextOnly)
    }

    @Test func maximumEffortIsSentThroughOpenAIResponses() async throws {
        CatalogURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (200, "application/json", Data(#"{"data":[{"id":"gpt-6-luna"}]}"#.utf8)) }
            let body = try requestBody(request)
            #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "max")
            return (200, "text/event-stream", Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8))
        }
        let provider = OpenAIProvider(credential: { "key" }, session: catalogSession())
        try await drain(provider, request: .init(conversationID: UUID(), modelID: "gpt-6-luna", messages: [], reasoningEffort: .max))
    }

    @Test func budgetBasedProvidersRejectMaximumInsteadOfInventingABudget() async {
        let model = AIModel(id: "fixture", capabilities: .init(reasoningEfforts: [.max]))
        let providers: [any AIProvider] = [
            AnthropicProvider(models: [model], credential: { "key" }, session: catalogSession()),
            GeminiProvider(models: [model], credential: { "key" }, session: catalogSession())
        ]
        CatalogURLProtocol.handler = { request in
            #expect(request.httpMethod == "GET")
            return (503, "application/json", Data())
        }
        for provider in providers {
            await #expect(throws: ProviderError.unsupportedReasoningEffort(model: "fixture", effort: .max)) {
                try await drain(provider, request: .init(conversationID: UUID(), modelID: "fixture", messages: [], reasoningEffort: .max))
            }
        }
    }

    @Test func parsesAllOfficialCatalogWireShapesAndCapabilities() async {
        let fixtures: [(String, any DynamicModelCatalogProviding, String)] = [
            ("/v1/models", OpenAIProvider(credential: { "openai-key" }, session: catalogSession()), #"{"data":[{"id":"gpt-5-test","object":"model"}]}"#),
            ("/api/v1/models", OpenRouterProvider(credential: { "router-key" }, session: catalogSession()), #"{"data":[{"id":"vendor/reasoner","name":"Reasoner","context_length":128000,"top_provider":{"max_completion_tokens":8192},"architecture":{"input_modalities":["text","image"],"output_modalities":["text"]},"supported_parameters":["reasoning","tools"]}]}"#),
            ("/v1/models", AnthropicProvider(credential: { "anthropic-key" }, session: catalogSession()), #"{"data":[{"type":"model","id":"claude-4-test","display_name":"Claude Test"}]}"#),
            ("/v1beta/models", GeminiProvider(credential: { "gemini-key" }, session: catalogSession()), #"{"models":[{"name":"models/gemini-2.5-test","displayName":"Gemini Test","inputTokenLimit":1000000,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent"]}]}"#),
            ("/api/tags", OllamaProvider(session: catalogSession()), #"{"models":[{"name":"local-thinking","capabilities":["vision","tools","thinking"]}]}"#)
        ]
        for (path, provider, fixture) in fixtures {
            CatalogURLProtocol.handler = { request in
                #expect(request.url?.path == path)
                return (200, "application/json", Data(fixture.utf8))
            }
            let snapshot = await provider.modelCatalog(forceRefresh: true)
            #expect(snapshot.source == .dynamic); #expect(snapshot.models.count == 1)
            #expect(snapshot.models[0].capabilities.reasoningEfforts.contains(.high))
        }
    }

    @Test func ollamaFetchesMissingCapabilitiesWithoutDroppingAnUnavailableModel() async throws {
        CatalogURLProtocol.handler = { request in
            if request.url?.path == "/api/tags" {
                #expect(request.httpMethod == "GET")
                return (200, "application/json", Data(#"{"models":[{"name":"local-tools"},{"model":"local-gone"},{"name":"inline-text","capabilities":["completion"]}]}"#.utf8))
            }
            #expect(request.url?.path == "/api/show")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let model = try #require(try requestBody(request)["model"] as? String)
            if model == "local-tools" {
                return (200, "application/json", Data(#"{"capabilities":["completion","tools","vision","thinking"]}"#.utf8))
            }
            #expect(model == "local-gone")
            return (404, "application/json", Data())
        }
        let snapshot = await OllamaProvider(session: catalogSession()).modelCatalog(forceRefresh: true)
        #expect(snapshot.source == .dynamic)
        #expect(snapshot.models.map(\.id) == ["inline-text", "local-gone", "local-tools"])
        #expect(snapshot.models.first { $0.id == "local-tools" }?.capabilities.inputModalities == [.text, .image, .tools])
        #expect(snapshot.models.first { $0.id == "local-tools" }?.capabilities.reasoningEfforts.contains(.high) == true)
        #expect(snapshot.models.first { $0.id == "local-gone" }?.capabilities.inputModalities == [.text])
    }

    @Test func fallbackIsExplicitAndCacheAvoidsSecondFetch() async {
        let calls = LockedCounter()
        CatalogURLProtocol.handler = { _ in calls.increment(); return (503, "application/json", Data("busy".utf8)) }
        let provider = OpenAIProvider(credential: { "key" }, session: catalogSession())
        let first = await provider.modelCatalog(forceRefresh: false), second = await provider.modelCatalog(forceRefresh: false)
        #expect(first.source == .builtInFallback && first.isStale && first.errorDescription != nil)
        #expect(second.models == first.models); #expect(calls.value == 1)
    }

    @Test func encodesProviderSpecificReasoningAndRejectsUnsupportedOrRemovedModels() async throws {
        let cases: [(any AIProvider, String, @Sendable ([String: Any]) throws -> Void, Data)] = [
            (OpenAIProvider(credential: { "key" }, session: catalogSession()), "gpt-5-test", { body in #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "high") }, Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8)),
            (OpenRouterProvider(credential: { "key" }, session: catalogSession()), "vendor/reasoner", { body in #expect((body["reasoning"] as? [String: Any])?["effort"] as? String == "high") }, Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)),
            (AnthropicProvider(credential: { "key" }, session: catalogSession()), "claude-4-test", { body in #expect((body["thinking"] as? [String: Any])?["budget_tokens"] as? Int == 8192) }, Data("data: {\"type\":\"message_stop\"}\n\n".utf8)),
            (GeminiProvider(credential: { "key" }, session: catalogSession()), "gemini-2.5-test", { body in let generation = body["generationConfig"] as? [String: Any]; #expect((generation?["thinkingConfig"] as? [String: Any])?["thinkingBudget"] as? Int == 8192) }, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n".utf8)),
            (OllamaProvider(session: catalogSession()), "local-thinking", { body in #expect(body["think"] as? String == "high") }, Data("{\"done\":true,\"done_reason\":\"stop\"}\n".utf8))
        ]
        let catalogs = [
            #"{"data":[{"id":"gpt-5-test"}]}"#, #"{"data":[{"id":"vendor/reasoner","supported_parameters":["reasoning"]}]}"#,
            #"{"data":[{"id":"claude-4-test"}]}"#, #"{"models":[{"name":"models/gemini-2.5-test","supportedGenerationMethods":["generateContent"]}]}"#,
            #"{"models":[{"name":"local-thinking","capabilities":["thinking"]}]}"#
        ]
        for (index, entry) in cases.enumerated() {
            CatalogURLProtocol.handler = { request in
                if request.httpMethod == "GET" { return (200, "application/json", Data(catalogs[index].utf8)) }
                try entry.2(requestBody(request)); return (200, entry.0.descriptor.id == "ollama" ? "application/x-ndjson" : "text/event-stream", entry.3)
            }
            try await drain(entry.0, request: .init(conversationID: UUID(), modelID: ModelID(rawValue: entry.1), messages: [], reasoningEffort: .high))
        }

        CatalogURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (200, "application/json", Data(#"{"data":[{"id":"present"}]}"#.utf8)) }
            return (200, "text/event-stream", Data())
        }
        let provider = OpenAIProvider(credential: { "key" }, session: catalogSession())
        do { try await drain(provider, request: .init(conversationID: UUID(), modelID: "removed", messages: [])); Issue.record("expected removed model rejection") }
        catch { #expect(error as? ProviderError == .modelUnavailable("removed")) }

        let safe = OpenRouterProvider(models: [.init(id: "safe")], credential: { "key" }, session: catalogSession())
        CatalogURLProtocol.handler = { _ in (503, "application/json", Data()) }
        do { try await drain(safe, request: .init(conversationID: UUID(), modelID: "safe", messages: [], reasoningEffort: .high)); Issue.record("expected unsupported effort") }
        catch { #expect(error as? ProviderError == .unsupportedReasoningEffort(model: "safe", effort: .high)) }
    }

    @Test func rejectsCatalogBoundsContentTypeAuthAndCrossOriginFinalURL() async {
        let fixture = "catalog-credential-fixture"
        let provider = OpenAIProvider(credential: { fixture }, session: catalogSession())
        CatalogURLProtocol.handler = { _ in (401, "application/json", Data("unauthorized: \(fixture)".utf8)) }
        let failed = await provider.modelCatalog(forceRefresh: true)
        #expect(failed.errorDescription?.contains("authentication") == true)
        #expect(failed.errorDescription?.contains(fixture) == false)
        CatalogURLProtocol.handler = { _ in (200, "text/html", Data("<html>".utf8)) }
        #expect((await provider.modelCatalog(forceRefresh: true)).source == .builtInFallback)
        CatalogURLProtocol.responseURL = URL(string: "https://attacker.invalid/models")
        CatalogURLProtocol.handler = { _ in (200, "application/json", Data(#"{"data":[{"id":"stolen"}]}"#.utf8)) }
        #expect((await provider.modelCatalog(forceRefresh: true)).errorDescription?.contains("cross-origin") == true)
        CatalogURLProtocol.responseURL = nil
        let rows = String(repeating: #"{"id":"x"},"#, count: 1_001)
        CatalogURLProtocol.handler = { _ in (200, "application/json", Data("{\"data\":[\(rows){\"id\":\"last\"}]}".utf8)) }
        #expect((await provider.modelCatalog(forceRefresh: true)).isStale)
        var oversized = Data(#"{"data":[{"id":"large-catalog"}]}"#.utf8)
        oversized.append(Data(repeating: 0x20, count: 2_000_001 - oversized.count))
        let oversizedBody = oversized
        CatalogURLProtocol.handler = { _ in (200, "application/json", oversizedBody) }
        CatalogURLProtocol.finishesLoading = false
        defer { CatalogURLProtocol.finishesLoading = true }
        let request = Task { await provider.modelCatalog(forceRefresh: true) }
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            request.cancel()
        }
        let truncated = await request.value
        deadline.cancel()
        #expect(truncated.errorDescription?.contains("response exceeds 2 MB") == true)
        #expect(!truncated.models.contains(where: { $0.id == "large-catalog" }))
    }

    @Test func staleRefreshGenerationCannotOverwriteNewerCatalog() async {
        let calls = LockedCounter()
        CatalogURLProtocol.responseURL = nil
        CatalogURLProtocol.handler = { _ in
            let ordinal = calls.incrementAndGet()
            if ordinal == 1 { Thread.sleep(forTimeInterval: 0.08) } else { Thread.sleep(forTimeInterval: 0.01) }
            let id = ordinal == 1 ? "older" : "newer"
            return (200, "application/json", Data("{\"data\":[{\"id\":\"\(id)\"}]}".utf8))
        }
        let provider = OpenAIProvider(credential: { "key" }, session: catalogSession())
        let first = Task { await provider.modelCatalog(forceRefresh: true) }
        try? await Task.sleep(for: .milliseconds(5))
        let second = Task { await provider.modelCatalog(forceRefresh: true) }
        #expect(await second.value.models.first?.id == "newer")
        _ = await first.value
        #expect(await provider.modelCatalog(forceRefresh: false).models.first?.id == "newer")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock(); private var storage = 0
    func increment() { lock.lock(); storage += 1; lock.unlock() }
    func incrementAndGet() -> Int { lock.lock(); defer { lock.unlock() }; storage += 1; return storage }
    var value: Int { lock.lock(); defer { lock.unlock() }; return storage }
}
