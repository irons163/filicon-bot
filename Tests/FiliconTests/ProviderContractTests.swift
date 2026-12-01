import Foundation
import CoreGraphics
import ImageIO
import Testing
import CustomDump
@testable import FiliconDomain
@testable import FiliconProviderKit
import FiliconAppServices

private final class ContractURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private func contractSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ContractURLProtocol.self]
    return URLSession(configuration: configuration)
}

private func contractImageBytes(type: String, frames: Int = 1) throws -> Data {
    if type == "org.webmproject.webp" { return StaticWebPFixture.lossless }
    let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
        bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let bytes = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(bytes, type as CFString, frames, nil))
    for i in 0..<frames {
        context.setFillColor(CGColor(red: 1, green: i == 0 ? 0 : 1, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    }
    try #require(CGImageDestinationFinalize(destination))
    return bytes as Data
}

private func contractImagePixels(_ bytes: Data) throws -> Data {
    let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
        bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: try #require(context.data), count: image.width * image.height * 4)
}

private func jsonBody(_ request: URLRequest) throws -> [String: Any] {
    let data: Data
    if let body = request.httpBody {
        data = body
    } else if let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }
        var collected = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeContentData) }
            if count == 0 { break }
            collected.append(buffer, count: count)
        }
        data = collected
    } else {
        throw ProviderError.malformedEvent("missing request body")
    }
    guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw ProviderError.malformedEvent("missing request body")
    }
    return body
}

private func collect(_ provider: any AIProvider, model: ModelID = "fixture", messages: [ChatMessage] = []) async throws -> [InferenceEvent] {
    var events: [InferenceEvent] = []
    for try await event in provider.stream(.init(conversationID: UUID(), modelID: model, messages: messages)) { events.append(event) }
    return events
}

private func collect(_ provider: any AIProvider, request: InferenceRequest) async throws -> [InferenceEvent] {
    var events: [InferenceEvent] = []
    for try await event in provider.stream(request) { events.append(event) }
    return events
}

private struct OllamaEchoFixture: ToolExecutor {
    let descriptor = ToolDescriptor(name: "echo_fixture", inputSchema: Data(#"{"type":"object","properties":{"value":{"type":"integer"}},"required":["value"]}"#.utf8))

    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        let arguments = try #require(JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Int])
        let value = try #require(arguments["value"])
        return .init(callID: call.id, content: [.text("value=\(value)")])
    }
}

@Suite(.serialized)
struct ProviderContractTests {
    @Test func ollamaStreamsAndReturnsMultipleToolResultsAcrossRounds() async throws {
        let model = AIModel(id: "fixture", capabilities: .init(inputModalities: [.text, .tools],
                                                               reasoningEfforts: [.disabled, .low]))
        let executor = OllamaEchoFixture()
        ContractURLProtocol.handler = { request in
            if request.url?.path == "/api/tags" { return (503, Data()) }
            #expect(request.url?.path == "/api/chat")
            let body = try jsonBody(request)
            let tools = try #require(body["tools"] as? [[String: Any]])
            let tool = try #require(tools.first?["function"] as? [String: Any])
            #expect(tool["name"] as? String == "echo_fixture")
            #expect(tool["parameters"] is [String: Any])
            #expect(body["think"] as? String == "low")
            let messages = try #require(body["messages"] as? [[String: Any]])
            let previousResults = messages.filter { $0["role"] as? String == "tool" }
            if previousResults.isEmpty {
                return (200, Data(("""
                {"message":{"thinking":"Reviewing"},"done":false}
                {"message":{"thinking":" fixture.","content":"Working."},"done":false}
                {"message":{"tool_calls":[{"function":{"index":0,"name":"echo_fixture","arguments":{"value":1}}}]},"done":false}
                {"message":{"tool_calls":[{"function":{"index":1,"name":"echo_fixture","arguments":{"value":2}}}]},"done":false}
                {"done":true,"done_reason":"stop"}
                """ + "\n").utf8))
            }
            let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
            #expect(assistant["content"] as? String == "Working.")
            #expect(assistant["thinking"] as? String == "Reviewing fixture.")
            let calls = try #require(assistant["tool_calls"] as? [[String: Any]])
            #expect(calls.count == 2)
            #expect(calls.compactMap { $0["id"] as? String } == Array(previousResults.prefix(2)).compactMap { $0["tool_call_id"] as? String })
            #expect(previousResults.allSatisfy { $0["tool_name"] as? String == "echo_fixture" })
            if previousResults.count == 2 {
                return (200, Data(#"{"message":{"tool_calls":[{"function":{"index":0,"name":"echo_fixture","arguments":{"value":3}}}]},"done":true,"done_reason":"stop"}"#.utf8))
            }
            #expect(previousResults.compactMap { $0["content"] as? String } == ["value=1", "value=2", "value=3"])
            return (200, Data(#"{"message":{"content":"Finished."},"done":true,"done_reason":"stop"}"#.utf8))
        }
        let loop = ToolLoop(provider: OllamaProvider(models: [model], session: contractSession()), catalog: ToolCatalog([executor]))
        let context = ToolContext(conversationID: UUID())
        let request = InferenceRequest(conversationID: context.conversationID, modelID: model.id,
                                       messages: [.init(role: .user, text: "Count the fixtures.")], reasoningEffort: .low)
        var events: [InferenceEvent] = []
        for try await event in await loop.run(request, context: context) { events.append(event) }
        let calls = events.compactMap { if case .toolCallCompleted(let call) = $0 { call } else { nil } }
        #expect(calls.count == 3)
        #expect(Set(calls.map(\.id)).count == 3)
        #expect(events.contains(.reasoningDelta("Reviewing")))
        #expect(events.contains(.textDelta("Finished.")))
        #expect(events.last == .completed(.stop))
    }

    @Test func ollamaTextModelOmitsHostToolsAndRejectsRequiredTool() async throws {
        ContractURLProtocol.handler = { request in
            if request.url?.path == "/api/tags" { return (503, Data()) }
            let body = try jsonBody(request)
            #expect(body["tools"] == nil)
            return (200, Data(#"{"message":{"content":"Plain chat."},"done":true,"done_reason":"stop"}"#.utf8))
        }
        let provider = OllamaProvider(models: [.init(id: "fixture")], session: contractSession())
        let executor = OllamaEchoFixture()
        let id = UUID()
        let request = InferenceRequest(conversationID: id, modelID: "fixture", messages: [], tools: [executor.descriptor])
        #expect(try await collect(provider, request: request).contains(.textDelta("Plain chat.")))
        let required = InferenceRequest(conversationID: id, modelID: "fixture", messages: [], tools: [executor.descriptor],
                                        terminalTool: executor.descriptor.name)
        await #expect(throws: ProviderError.unsupportedAttachment("tools")) {
            _ = try await collect(provider, request: required)
        }
    }

    @Test func ollamaRejectsUnofferedToolInTextResponse() async throws {
        ContractURLProtocol.handler = { request in
            if request.url?.path == "/api/tags" { return (503, Data()) }
            return (200, Data(#"{"message":{"tool_calls":[{"function":{"name":"unoffered","arguments":{}}}]},"done":true,"done_reason":"stop"}"#.utf8))
        }
        let provider = OllamaProvider(session: contractSession())
        await #expect(throws: ProviderError.malformedEvent("Invalid or unoffered Ollama tool call")) {
            _ = try await collect(provider)
        }
    }

    @Test func openAIResponsesUsesCompatiblePublishingSchemaWithoutImplicitStrictMode() async throws {
        let publisher = AgentUserMessageTool(conversationID: UUID(), publish: { _ in })
        let descriptor = publisher.descriptor
        let originalSchemaData = descriptor.inputSchema
        let input = InferenceRequest(conversationID: UUID(), modelID: "fixture",
            messages: [.init(role: .user, text: "Test")], tools: [descriptor])
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let tool = try #require((body["tools"] as? [[String: Any]])?.first)
            #expect(tool["name"] as? String == "SendMessage")
            #expect(tool["strict"] as? Bool == false)
            let parameters = try #require(tool["parameters"] as? NSDictionary)
            var expected = try #require(JSONSerialization.jsonObject(with: originalSchemaData) as? [String: Any])
            #expect(expected["anyOf"] != nil)
            expected.removeValue(forKey: "anyOf")
            expected.removeValue(forKey: "allOf")
            expected["required"] = ["type"]
            #expect(parameters == (expected as NSDictionary))
            return (200, Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8))
        }
        let events = try await collect(OpenAIProvider(credential: { "fixture" }, session: contractSession()), request: input)
        #expect(events.contains(.completed(.stop)))
    }

    @Test func openAIResponsesForcesOneStrictTextPublication() async throws {
        let descriptor = AgentUserMessageTool(conversationID: UUID(), publish: { _ in }).descriptor
        let input = InferenceRequest(conversationID: UUID(), modelID: "fixture",
            messages: [.init(role: .user, text: "Read the attachment")], tools: [descriptor], terminalTool: "SendMessage")
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            #expect(body["tool_choice"] as? [String: String] == ["type": "function", "name": "SendMessage"])
            #expect(body["parallel_tool_calls"] as? Bool == false)
            let tool = try #require((body["tools"] as? [[String: Any]])?.first)
            #expect(tool["strict"] as? Bool == true)
            let parameters = try #require(tool["parameters"] as? [String: Any])
            let properties = try #require(parameters["properties"] as? [String: [String: Any]])
            #expect(Set(properties.keys) == ["type", "content"])
            #expect(properties["type"]?["enum"] as? [String] == ["text"])
            #expect(parameters["required"] as? [String] == ["type", "content"])
            #expect(parameters["additionalProperties"] as? Bool == false)
            return (200, Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8))
        }
        _ = try await collect(OpenAIProvider(credential: { "fixture" }, session: contractSession()), request: input)
    }

    @Test func openAIResponsesOnlyRelaxesTheHostPublishingToolAtTheRoot() async throws {
        let original: [String: Any] = ["type": "object", "properties": ["type": ["type": "string"], "value": ["anyOf": [["type": "string"], ["type": "integer"]]]],
            "anyOf": [["required": ["value"]]], "allOf": [["type": "object"]], "required": ["value"], "additionalProperties": false]
        let data = try JSONSerialization.data(withJSONObject: original)
        let hostDescription = AgentUserMessageTool(conversationID: UUID(), publish: { _ in }).descriptor.description
        let tools = [ToolDescriptor(name: "SendMessage", description: hostDescription, inputSchema: data),
                     ToolDescriptor(name: "OtherTool", inputSchema: data),
                     ToolDescriptor(name: "SendMessage", description: "Unrelated tool", inputSchema: data)]
        let input = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [], tools: tools)
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let entries = try #require(body["tools"] as? [[String: Any]])
            #expect(entries[0]["strict"] as? Bool == false)
            #expect(entries[1]["strict"] == nil && entries[2]["strict"] == nil)
            let sending = try #require(entries.first?["parameters"] as? [String: Any])
            let other = try #require(entries[1]["parameters"] as? NSDictionary)
            let unrelated = try #require(entries[2]["parameters"] as? NSDictionary)
            #expect(sending["anyOf"] == nil && sending["allOf"] == nil)
            #expect(sending["required"] as? [String] == ["value", "type"])
            let properties = try #require(sending["properties"] as? [String: [String: Any]])
            #expect(properties["value"]?["anyOf"] != nil)
            let originalObject = try #require(JSONSerialization.jsonObject(with: data) as? NSDictionary)
            #expect(other == originalObject)
            #expect(unrelated == originalObject)
            return (200, Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8))
        }
        _ = try await collect(OpenAIProvider(credential: { "fixture" }, session: contractSession()), request: input)
    }

    @Test func openAIResponsesCanonicalizesOnlyUnambiguousHostTextCalls() async throws {
        let host = AgentUserMessageTool(conversationID: UUID(), publish: { _ in }).descriptor
        let unrelated = ToolDescriptor(name: "SendMessage", description: "Unrelated tool")
        let examples: [(ToolDescriptor, String, String?)] = [
            (host, #"{"content":"hello"}"#, "text"),
            (host, #"{"content":"hello","channel":"slack:example"}"#, nil),
            (host, #"{"content":"hello","images":[]}"#, nil),
            (host, #"{"content":"hello","type":"other"}"#, "other"),
            (host, #"{"content":null}"#, nil),
            (unrelated, #"{"content":"hello"}"#, nil)
        ]
        for (descriptor, arguments, expectedType) in examples {
            let event: [String: Any] = ["type": "response.output_item.done", "item": ["id": "item-1", "call_id": "call-1", "type": "function_call", "name": "SendMessage", "arguments": arguments]]
            let eventData = try JSONSerialization.data(withJSONObject: event)
            let stream = Data(("data: " + String(decoding: eventData, as: UTF8.self) + "\n\ndata: {\"type\":\"response.completed\",\"response\":{}}\n\n").utf8)
            ContractURLProtocol.handler = { _ in (200, stream) }
            let request = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [], tools: [descriptor])
            let events = try await collect(OpenAIProvider(credential: { "fixture" }, session: contractSession()), request: request)
            let call = try #require(events.compactMap { event -> NormalizedToolCall? in
                if case .toolCallCompleted(let call) = event { return call }; return nil
            }.first)
            let actual = try #require(JSONSerialization.jsonObject(with: call.argumentsJSON) as? NSDictionary)
            let source = try #require(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? NSDictionary)
            #expect(actual["type"] as? String == expectedType)
            if expectedType == "text" {
                #expect(actual["content"] as? String == "hello")
                #expect(actual.count == 2)
            } else { #expect(actual == source) }
        }
    }

    @Test func anthropicRejectsNonPDFDocumentsWithAnOfflineCatalog() async throws {
        let bytes = Data("Synthetic document".utf8)
        let attachment = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "example.txt",
            mimeType: "text/plain", byteCount: Int64(bytes.count), kind: .document, createdAt: .distantPast)
        let message = ChatMessage(role: .user, text: "Read the document", attachments: [attachment])
        let request = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [message],
            attachmentsByMessageID: [message.id: [.init(metadata: attachment, data: bytes)]])
        let provider = AnthropicProvider(credential: { "fixture-key" }, session: contractSession())
        let acceptedInput = try #require(provider.descriptor.attachmentInput)
        #expect(acceptedInput.kinds.contains(.document))
        #expect(!acceptedInput.accepts(attachment))
        ContractURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (503, Data()) }
            Issue.record("An unsupported attachment started an inference request")
            throw ProviderError.invalidResponse
        }
        await #expect(throws: ProviderError.unsupportedAttachment(attachment.filename)) {
            _ = try await collect(provider, request: request)
        }
    }

    @Test func openAIResponsesSendsPDFOnlyWithImageCapableModelsAndChecksActualBytes() async throws {
        let bytes = Data("%PDF-1.7 synthetic document".utf8)
        let pdf = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "example.pdf",
            mimeType: "application/pdf", byteCount: Int64(bytes.count), kind: .document, createdAt: .distantPast)
        let message = ChatMessage(role: .user, text: "Read the PDF", attachments: [pdf])
        let visual = AIModel(id: "visual", capabilities: .init(inputModalities: [.text, .document, .image]))
        let textual = AIModel(id: "textual", capabilities: .init(inputModalities: [.text, .document]))
        let provider = OpenAIProvider(models: [visual, textual], credential: { "fixture" }, session: contractSession())
        let transport = try #require(provider.descriptor.attachmentInput)
        let limit = try #require(transport.maximumDocumentBytesPerRequest)
        #expect(limit == 50_000_000)
        #expect(transport.remainingDocumentBytes(limit, for: .document, byteCount: limit) == nil)
        #expect(transport.remainingDocumentBytes(23, for: .document, byteCount: 23) == 0)
        #expect(transport.remainingDocumentBytes(0, for: .image, byteCount: 12) == 0)
        #expect(!transport.accepts(pdf, model: textual.capabilities))

        ContractURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (503, Data()) }
            Issue.record("An unsupported or oversized file was submitted for inference")
            throw ProviderError.invalidResponse
        }
        let unsupported = InferenceRequest(conversationID: UUID(), modelID: textual.id, messages: [message],
            attachmentsByMessageID: [message.id: [.init(metadata: pdf, data: bytes)]])
        await #expect(throws: ProviderError.unsupportedAttachment(pdf.filename)) {
            _ = try await collect(provider, request: unsupported)
        }
        let large = Data(count: Int(limit / 2 + 1))
        let overflow = InferenceRequest(conversationID: UUID(), modelID: visual.id, messages: [message],
            attachmentsByMessageID: [message.id: Array(repeating: .init(metadata: pdf, data: large), count: 2)])
        await #expect(throws: ProviderError.documentInputLimit) {
            _ = try await collect(provider, request: overflow)
        }

        ContractURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (503, Data()) }
            let body = try jsonBody(request)
            #expect(request.url?.path == "/v1/responses")
            let rows = try #require(body["input"] as? [[String: Any]])
            let parts = try #require(rows.first?["content"] as? [[String: String]])
            #expect(parts == [
                ["type": "input_text", "text": "Read the PDF"],
                ["type": "input_file", "filename": "example.pdf",
                 "file_data": "data:application/pdf;base64,\(bytes.base64EncodedString())"],
            ])
            return (200, Data("data: {\"type\":\"response.completed\",\"response\":{}}\n\n".utf8))
        }
        let accepted = InferenceRequest(conversationID: UUID(), modelID: visual.id, messages: [message],
            attachmentsByMessageID: [message.id: [.init(metadata: pdf, data: bytes)]])
        let events = try await collect(provider, request: accepted)
        #expect(events.contains(.completed(.stop)))
    }

    @Test func promptAudioAndEmbeddedPDFReachGeminiWithoutChangingRoles() async throws {
        let audio = Data([1, 2, 3]), pdf = Data([4, 5, 6])
        let audioFile = try PreparedAgentPublicationFile(bytes: audio, filename: "prompt.wav")
        let pdfFile = try PreparedAgentPublicationFile(bytes: pdf, filename: "prompt.pdf")
        let audioMeta = AttachmentMetadata(id: audioFile.digest, filename: audioFile.filename, mimeType: "audio/wav",
            byteCount: Int64(audio.count), kind: .audio, createdAt: .distantPast)
        let pdfMeta = AttachmentMetadata(id: pdfFile.digest, filename: pdfFile.filename, mimeType: "application/pdf",
            byteCount: Int64(pdf.count), kind: .document, createdAt: .distantPast)
        let human = ChatMessage(role: .user, text: "", attachments: [audioMeta])
        let example = ChatMessage(role: .assistant, text: "Resource: fixture://report", attachments: [pdfMeta])
        let request = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [human, example],
            attachmentsByMessageID: [human.id: [.init(metadata: audioMeta, data: audio)],
                                     example.id: [.init(metadata: pdfMeta, data: pdf)]])
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), rows = try #require(body["contents"] as? [[String: Any]])
            #expect(rows.compactMap { $0["role"] as? String } == ["user", "model"])
            let humanParts = try #require(rows[0]["parts"] as? [[String: Any]])
            let modelParts = try #require(rows[1]["parts"] as? [[String: Any]])
            let audioPart = try #require(humanParts.first?["inlineData"] as? [String: Any])
            let pdfPart = try #require(modelParts.last?["inlineData"] as? [String: Any])
            #expect(audioPart["mimeType"] as? String == "audio/wav")
            #expect(audioPart["data"] as? String == audio.base64EncodedString())
            #expect(pdfPart["mimeType"] as? String == "application/pdf")
            #expect(pdfPart["data"] as? String == pdf.base64EncodedString())
            return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n".utf8))
        }
        _ = try await collect(GeminiProvider(credential: { "fixture" }, session: contractSession()), request: request)
    }

    @Test(arguments: ["responses", "chat", "anthropic", "gemini", "ollama"])
    func promptHistoryPreservesRolesAndAssistantImageOnProviderWire(format: String) async throws {
        let bytes = try contractImageBytes(type: "public.png")
        let file = try PreparedAgentPublicationFile(bytes: bytes, filename: "prompt.png")
        let metadata = AttachmentMetadata(id: file.digest, filename: file.filename, mimeType: "image/png",
            byteCount: Int64(bytes.count), kind: .image, createdAt: .distantPast)
        let user = ChatMessage(role: .user, text: "Prompt input")
        let example = ChatMessage(role: .assistant, text: "", attachments: [metadata])
        let next = ChatMessage(role: .user, text: "Continue")
        let request = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [user, example, next],
                                       attachmentsByMessageID: [example.id: [.init(metadata: metadata, data: bytes)]])
        let encoded = bytes.base64EncodedString(), dataURL = "data:image/png;base64,\(encoded)"
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let key = format == "responses" ? "input" : format == "gemini" ? "contents" : "messages"
            let rows = try #require(body[key] as? [[String: Any]])
            #expect(rows.compactMap { $0["role"] as? String } == ["user", format == "gemini" ? "model" : "assistant", "user"])
            switch format {
            case "responses":
                let parts = try #require(rows[1]["content"] as? [[String: Any]])
                #expect(parts.first?["type"] as? String == "input_image")
                #expect(parts.first?["image_url"] as? String == dataURL)
            case "chat":
                let parts = try #require(rows[1]["content"] as? [[String: Any]])
                #expect((parts.first?["image_url"] as? [String: Any])?["url"] as? String == dataURL)
            case "anthropic":
                let parts = try #require(rows[1]["content"] as? [[String: Any]])
                #expect((parts.first?["source"] as? [String: Any])?["data"] as? String == encoded)
            case "gemini":
                let parts = try #require(rows[1]["parts"] as? [[String: Any]])
                #expect((parts.first?["inlineData"] as? [String: Any])?["data"] as? String == encoded)
            default: #expect((rows[1]["images"] as? [String]) == [encoded])
            }
            let completion: String
            switch format {
            case "responses": completion = "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n"
            case "chat": completion = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
            case "anthropic": completion = "data: {\"type\":\"message_stop\"}\n\n"
            case "gemini": completion = "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n"
            default: completion = "{\"done\":true,\"done_reason\":\"stop\"}\n"
            }
            return (200, Data(completion.utf8))
        }
        let provider: any AIProvider
        switch format {
        case "responses": provider = OpenAIProvider(credential: { "fixture" }, session: contractSession())
        case "chat": provider = OpenRouterProvider(credential: { "fixture" }, session: contractSession())
        case "anthropic": provider = AnthropicProvider(credential: { "fixture" }, session: contractSession())
        case "gemini": provider = GeminiProvider(credential: { "fixture" }, session: contractSession())
        default: provider = OllamaProvider(session: contractSession())
        }
        _ = try await collect(provider, request: request)
    }

    @Test(arguments: ["responses", "chat", "anthropic", "gemini"])
    func privateTextOnlyExchangeDoesNotInventEmptyToolCallsOrResultMessages(format: String) async throws {
        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let rowKey = format == "responses" ? "input" : format == "gemini" ? "contents" : "messages"
            let rows = try #require(body[rowKey] as? [[String: Any]])
            expectNoDifference(rows.count, 2)
            let last = try #require(rows.last)
            expectNoDifference(last["role"] as? String, format == "gemini" ? "model" : "assistant")
            #expect(last["tool_calls"] == nil)
            if format == "anthropic" {
                let content = try #require(last["content"] as? [[String: String]])
                expectNoDifference(content, [["type": "text", "text": "PRIVATE_EPHEMERAL_RESULT"]])
            } else if format == "gemini" {
                let parts = try #require(last["parts"] as? [[String: String]])
                expectNoDifference(parts, [["text": "PRIVATE_EPHEMERAL_RESULT"]])
            } else { expectNoDifference(last["content"] as? String, "PRIVATE_EPHEMERAL_RESULT") }
            let completion: String
            switch format {
            case "responses": completion = "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n"
            case "chat": completion = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
            case "anthropic": completion = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n"
            default: completion = "data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n"
            }
            return (200, Data(completion.utf8))
        }
        let provider: any AIProvider
        switch format {
        case "responses": provider = OpenAIProvider(credential: { "FAKE_KEY" }, session: contractSession())
        case "chat": provider = OpenRouterProvider(credential: { "FAKE_KEY" }, session: contractSession())
        case "anthropic": provider = AnthropicProvider(credential: { "FAKE_KEY" }, session: contractSession())
        default: provider = GeminiProvider(credential: { "FAKE_KEY" }, session: contractSession())
        }
        let request = InferenceRequest(conversationID: UUID(), modelID: "fixture", messages: [.init(role: .user, text: "Isolated initial input")],
            toolExchanges: [.init(assistantText: "PRIVATE_EPHEMERAL_RESULT", calls: [], results: []), .init(calls: [], results: [])])
        let events = try await collect(provider, request: request)
        #expect(events.contains(.completed(.stop)))
    }

    @Test func providerUsageIncludesCacheAndCostWithoutDoubleCountingCumulativeFrames() async throws {
        ContractURLProtocol.handler = { _ in
            let fixture = """
            data: {"type":"response.completed","response":{"usage":{"input_tokens":100,"output_tokens":20,"input_tokens_details":{"cached_tokens":40}}}}

            data: [DONE]

            """
            return (200, Data(fixture.utf8))
        }
        let openAI = try await collect(OpenAIProvider(credential: { "key" }, session: contractSession()))
        #expect(openAI.contains(.usage(.init(inputTokens: 100, outputTokens: 20, cacheReadTokens: 40))))

        ContractURLProtocol.handler = { _ in
            let fixture = """
            data: {"id":"r","choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":80,"completion_tokens":10,"prompt_tokens_details":{"cached_tokens":30},"cost":0.00125}}

            data: [DONE]

            """
            return (200, Data(fixture.utf8))
        }
        let router = try await collect(OpenRouterProvider(credential: { "key" }, session: contractSession()))
        #expect(router.contains(.usage(.init(inputTokens: 80, outputTokens: 10, cacheReadTokens: 30, costMicros: 1_250))))

        ContractURLProtocol.handler = { _ in
            let fixture = """
            data: {"type":"message_start","message":{"id":"a","usage":{"input_tokens":70,"output_tokens":0,"cache_read_input_tokens":25,"cache_creation_input_tokens":5}}}

            data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":9}}

            data: {"type":"message_stop"}

            """
            return (200, Data(fixture.utf8))
        }
        let anthropic = try await collect(AnthropicProvider(credential: { "key" }, session: contractSession()))
        var total = Usage()
        for case .usage(let value) in anthropic { total.mergeCumulative(value) }
        #expect(total == .init(inputTokens: 70, outputTokens: 9, cacheReadTokens: 25, cacheWriteTokens: 5))

        ContractURLProtocol.handler = { _ in
            let fixture = """
            data: {"candidates":[{"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":60,"candidatesTokenCount":8,"cachedContentTokenCount":22}}

            """
            return (200, Data(fixture.utf8))
        }
        let gemini = try await collect(GeminiProvider(credential: { "key" }, session: contractSession()))
        #expect(gemini.contains(.usage(.init(inputTokens: 60, outputTokens: 8, cacheReadTokens: 22))))
    }

    @Test func ssePreservesDataAndHandlesEveryLineEndingIncrementally() {
        var parser = SSEParser()
        #expect(parser.feed(Data("data:  leading and trailing  \r".utf8)) == [])
        #expect(parser.feed(Data("\ndata:\ttab-kept\r\rdata: last\n".utf8)) == [" leading and trailing  \n\ttab-kept"])
        #expect(parser.feed(Data("\n".utf8)) == ["last"])
        #expect(parser.feed(Data("data: [DONE]\n\n".utf8)) == ["[DONE]"])
    }

    @Test func openRouterUsesChatCompletionsPreservesSystemAndTerminates() async throws {
        ContractURLProtocol.handler = { request in
            if request.httpMethod == "GET" { return (503, Data()) }
            #expect(request.url?.path == "/api/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            let body = try jsonBody(request)
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.first?["role"] as? String == "system")
            #expect(messages.first?["content"] as? String == "rules")
            let fixture = "data: {\"id\":\"r1\",\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\r\n\r\ndata: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: [DONE]\r\n\r\n"
            return (200, Data(fixture.utf8))
        }
        let provider = OpenRouterProvider(credential: { "secret" }, session: contractSession())
        #expect(provider.descriptor.id == "openrouter")
        let events = try await collect(provider, messages: [.init(role: .system, text: "rules"), .init(role: .user, text: "hello")])
        #expect(events.contains(.responseStarted(id: "r1")))
        #expect(events.contains(.textDelta("hi")))
        #expect(events.filter { if case .completed = $0 { true } else { false } }.count == 1)
        #expect(events.contains(.completed(.stop)))
    }

    @Test func providerSpecificSystemShapesAreCorrect() async throws {
        let system = ChatMessage(role: .system, text: "rules")
        let user = ChatMessage(role: .user, text: "hello")

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            #expect(body["system"] as? String == "rules")
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.count == 1)
            return (200, Data("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n".utf8))
        }
        #expect(try await collect(AnthropicProvider(credential: { "key" }, session: contractSession()), messages: [system, user]).contains(.completed(.length)))

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let instruction = try #require(body["systemInstruction"] as? [String: Any])
            #expect(instruction["parts"] != nil)
            let contents = try #require(body["contents"] as? [[String: Any]])
            #expect(contents.count == 1)
            return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n".utf8))
        }
        #expect(try await collect(GeminiProvider(credential: { "key" }, session: contractSession()), messages: [system, user]).contains(.completed(.stop)))

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request)
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.first?["role"] as? String == "system")
            return (200, Data("{\"done\":true,\"done_reason\":\"stop\"}\n".utf8))
        }
        #expect(try await collect(OllamaProvider(session: contractSession()), messages: [system, user]).contains(.completed(.stop)))
    }

    @Test(arguments: ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"])
    func imageAttachmentsUseEachProvidersNativeWireShape(type: String) async throws {
        let bytes = try contractImageBytes(type: type), mime = try AgentImageStore.validate(bytes)
        let file = try PreparedAgentPublicationFile(bytes: bytes, filename: "pixel.bin")
        let date = Date(timeIntervalSince1970: 0)
        let metadata = AttachmentMetadata(id: file.digest, filename: file.filename, mimeType: mime,
            byteCount: Int64(bytes.count), kind: .image, createdAt: date)
        let message = ChatMessage(id: UUID(uuidString: "47000000-0000-0000-0000-000000000001")!,
            role: .user, text: "inspect", createdAt: date, attachments: [metadata])
        let request = InferenceRequest(
            conversationID: UUID(uuidString: "47000000-0000-0000-0000-000000000002")!, modelID: "fixture", messages: [message],
            attachmentsByMessageID: [message.id: [.init(metadata: metadata, data: bytes)]]
        )
        let encoded = bytes.base64EncodedString(), dataURL = "data:\(mime);base64,\(encoded)"

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), input = try #require(body["input"] as? [[String: Any]])
            let content = try #require(input[0]["content"] as? [[String: Any]])
            #expect(content.contains { $0["type"] as? String == "input_image" && $0["image_url"] as? String == dataURL })
            return (200, Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{}}}\n\ndata: [DONE]\n\n".utf8))
        }
        _ = try await collect(OpenAIProvider(credential: { "key" }, session: contractSession()), request: request)

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), messages = try #require(body["messages"] as? [[String: Any]])
            let content = try #require(messages[0]["content"] as? [[String: Any]])
            let image = try #require(content.first { $0["type"] as? String == "image" })
            #expect((image["source"] as? [String: Any])?["data"] as? String == encoded)
            #expect((image["source"] as? [String: Any])?["media_type"] as? String == mime)
            return (200, Data("data: {\"type\":\"message_stop\"}\n\n".utf8))
        }
        _ = try await collect(AnthropicProvider(credential: { "key" }, session: contractSession()), request: request)

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), contents = try #require(body["contents"] as? [[String: Any]])
            let parts = try #require(contents[0]["parts"] as? [[String: Any]])
            let inline = try #require(parts.last?["inlineData"] as? [String: Any])
            let encodedImage = try #require(inline["data"] as? String)
            let sent = try #require(Data(base64Encoded: encodedImage))
            expectNoDifference(inline["mimeType"] as? String, mime == "image/gif" ? "image/png" : mime)
            if mime == "image/gif" {
                expectNoDifference(try AgentImageStore.validate(sent), "image/png")
                expectNoDifference(try contractImagePixels(sent), try contractImagePixels(bytes))
            } else { expectNoDifference(sent, bytes) }
            return (200, Data("data: {\"candidates\":[{\"finishReason\":\"STOP\"}]}\n\n".utf8))
        }
        _ = try await collect(GeminiProvider(credential: { "key" }, session: contractSession()), request: request)

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), messages = try #require(body["messages"] as? [[String: Any]])
            #expect((messages[0]["images"] as? [String]) == [encoded])
            return (200, Data("{\"done\":true,\"done_reason\":\"stop\"}\n".utf8))
        }
        _ = try await collect(OllamaProvider(session: contractSession()), request: request)

        ContractURLProtocol.handler = { request in
            let body = try jsonBody(request), messages = try #require(body["messages"] as? [[String: Any]])
            let content = try #require(messages[0]["content"] as? [[String: Any]])
            let image = try #require(content.first { $0["type"] as? String == "image_url" })
            #expect((image["image_url"] as? [String: Any])?["url"] as? String == dataURL)
            return (200, Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8))
        }
        _ = try await collect(OpenRouterProvider(credential: { "key" }, session: contractSession()), request: request)
        expectNoDifference(request.messages, [message])
        expectNoDifference(request.attachmentsByMessageID, [message.id: [.init(metadata: metadata, data: bytes)]])
    }

    @Test(arguments: ["animated", "truncated", "wrong-type", "size", "wide", "tall", "pixels", "zero-width", "zero-height", "aggregate"])
    func geminiGIFConversionFailsBeforeInferenceHTTPForInvalidOrOverBudgetImages(fault: String) async throws {
        var bytes = try contractImageBytes(type: fault == "wrong-type" ? "public.png" : "com.compuserve.gif",
            frames: fault == "animated" ? 2 : 1)
        switch fault {
        case "truncated": bytes = Data(bytes.prefix(30))
        case "wide": bytes.replaceSubrange(6..<8, with: [0x01, 0x20])
        case "tall": bytes.replaceSubrange(8..<10, with: [0x01, 0x20])
        case "pixels": bytes.replaceSubrange(6..<10, with: [0xa1, 0x0f, 0xa0, 0x0f])
        case "zero-width": bytes.replaceSubrange(6..<8, with: [0, 0])
        case "zero-height": bytes.replaceSubrange(8..<10, with: [0, 0])
        default: break
        }
        let date = Date(timeIntervalSince1970: 0)
        let metadata = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "invalid.gif", mimeType: "image/gif",
            byteCount: Int64(bytes.count) + (fault == "size" ? 1 : 0), kind: .image, createdAt: date)
        var images: [InferenceAttachment] = [.init(metadata: metadata, data: bytes)]
        if fault == "aggregate" {
            images.insert(contentsOf: (0..<3).map { i in
                .init(metadata: .init(id: String(repeating: String(i), count: 64), filename: "large-\(i).png", mimeType: "image/png",
                    byteCount: 4 * 1_024 * 1_024, kind: .image, createdAt: date), data: Data(count: 4 * 1_024 * 1_024))
            }, at: 0)
        }
        let message = ChatMessage(id: UUID(uuidString: "47000000-0000-0000-0000-000000000003")!,
            role: .user, text: "inspect", createdAt: date, attachments: images.map(\.metadata))
        let request = InferenceRequest(conversationID: UUID(uuidString: "47000000-0000-0000-0000-000000000002")!,
            modelID: "fixture", messages: [message], attachmentsByMessageID: [message.id: images])
        ContractURLProtocol.handler = { request in
            if request.httpMethod == "GET" {
                expectNoDifference(request.url?.path, "/v1beta/models")
                return (503, Data()) // Offline catalog fallback, never an image inference.
            }
            Issue.record("Invalid GIF must not start a provider inference HTTP request")
            throw ProviderError.invalidResponse
        }
        await #expect(throws: ProviderError.unsupportedAttachment(metadata.filename)) {
            _ = try await collect(GeminiProvider(credential: { "fixture-key" }, session: contractSession()), request: request)
        }
    }

    @Test func geminiMapsLengthRefusalAndTruncatedEOF() async throws {
        ContractURLProtocol.handler = { _ in (200, Data("data: {\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}\n\n".utf8)) }
        #expect(try await collect(GeminiProvider(credential: { "key" }, session: contractSession())).contains(.completed(.length)))

        ContractURLProtocol.handler = { _ in (200, Data("data: {\"promptFeedback\":{\"blockReason\":\"SAFETY\"}}\n\n".utf8)) }
        do {
            _ = try await collect(GeminiProvider(credential: { "key" }, session: contractSession()))
            Issue.record("Expected refusal")
        } catch let error as ProviderError {
            guard case .refusal = error else { Issue.record("Unexpected error: \(error)"); return }
        }

        ContractURLProtocol.handler = { _ in (200, Data("data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"partial\"}]}}]}\n\n".utf8)) }
        do {
            _ = try await collect(GeminiProvider(credential: { "key" }, session: contractSession()))
            Issue.record("Expected truncated EOF")
        } catch let error as ProviderError {
            guard case .truncated = error else { Issue.record("Unexpected error: \(error)"); return }
        }
    }

    @Test(arguments: ["STOP", "MAX_TOKENS", "FINISH_REASON_UNSPECIFIED", "CANCELLED"])
    func geminiToolCallsCannotHideAnUnsuccessfulFinishReason(reason: String) async throws {
        ContractURLProtocol.handler = { _ in
            let fixture = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"id\":\"call-1\",\"name\":\"effect\",\"args\":{}}}]},\"finishReason\":\"\(reason)\"}]}\n\n"
            return (200, Data(fixture.utf8))
        }
        let events = try await collect(GeminiProvider(credential: { "fixture-key" }, session: contractSession()))
        let terminal = events.compactMap { if case .completed(let value) = $0 { value } else { nil } }
        let expected: FinishReason = switch reason {
        case "STOP": .toolUse
        case "MAX_TOKENS": .length
        case "CANCELLED": .cancelled
        default: .unknown
        }
        expectNoDifference(terminal, [expected])
    }

    @Test(arguments: ["MAX_TOKENS", "FINISH_REASON_UNSPECIFIED", "CANCELLED"])
    func geminiHTTPToolResponseMustFailBeforeTheHostExecutorRuns(reason: String) async throws {
        ContractURLProtocol.handler = { _ in
            let fixture = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"id\":\"call-1\",\"name\":\"effect\",\"args\":{}}}]},\"finishReason\":\"\(reason)\"}]}\n\n"
            return (200, Data(fixture.utf8))
        }
        let effects = ContractToolEffects()
        let loop = ToolLoop(provider: GeminiProvider(credential: { "fixture-key" }, session: contractSession()),
                            catalog: ToolCatalog([ContractEffectExecutor(effects: effects)]))
        let scope = UUID(uuidString: "00000000-0000-0000-0000-000000000302")!
        let run = await loop.start(.init(conversationID: scope, modelID: "fixture", messages: []), context: .init(conversationID: scope))
        do {
            for try await _ in run.events {}
            await run.finish()
            Issue.record("An unsuccessful Gemini tool response must fail")
        } catch {
            await run.cancelAndWait()
            switch reason {
            case "MAX_TOKENS": expectNoDifference(error as? ProviderError, .truncated("length"))
            case "CANCELLED": #expect(error is CancellationError)
            default: expectNoDifference(error as? ProviderError, .invalidResponse)
            }
        }
        let executions = await effects.executions
        expectNoDifference(executions, 0)
    }

    @Test func normalizesStreamAndHTTPFailures() async throws {
        ContractURLProtocol.handler = { _ in (200, Data("data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}\n\n".utf8)) }
        do {
            _ = try await collect(AnthropicProvider(credential: { "key" }, session: contractSession()))
            Issue.record("Expected rate limit")
        } catch let error as ProviderError {
            #expect(error == .rateLimit("busy"))
        }

        ContractURLProtocol.handler = { _ in (401, Data()) }
        do {
            _ = try await collect(OpenRouterProvider(credential: { "bad" }, session: contractSession()))
            Issue.record("Expected authentication error")
        } catch let error as ProviderError {
            guard case .authentication = error else { Issue.record("Unexpected error: \(error)"); return }
        }

        ContractURLProtocol.handler = { _ in (200, Data("{\"error\":\"model unavailable\"}\n".utf8)) }
        do {
            _ = try await collect(OllamaProvider(session: contractSession()))
            Issue.record("Expected transport error")
        } catch let error as ProviderError {
            #expect(error == .transport("model unavailable"))
        }
    }
}

private actor ContractToolEffects {
    private(set) var executions = 0
    func executed() { executions += 1 }
}

private struct ContractEffectExecutor: ToolExecutor {
    let descriptor = ToolDescriptor(name: "effect")
    let effects: ContractToolEffects
    func execute(_ call: NormalizedToolCall, context: ToolContext) async throws -> NormalizedToolResult {
        await effects.executed()
        return .init(callID: call.id, content: [.text("HOST_RESULT")])
    }
}
