import AppKit
import Foundation
import Testing
import CustomDump
import FiliconDomain
import FiliconAppServices
import FiliconProviderKit
@testable import Filicon

private actor DirectThreadProbe {
    private(set) var requests: [InferenceRequest] = []
    private(set) var errors: [Bool] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
    func record(_ result: NormalizedToolResult) { errors.append(result.isError) }
}

private struct DirectThreadProvider: InteractiveToolProvider {
    let tools: Bool
    let probe: DirectThreadProbe
    var descriptor: ProviderDescriptor { .init(id: "direct-thread-fixture", displayName: "Thread fixture", requiresAPIKey: false, supportsToolCalling: tools) }
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .image]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> { respond(request, execute: nil) }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> { respond(request, execute: executeTool) }
    private func respond(_ request: InferenceRequest, execute: (@Sendable (NormalizedToolCall) async throws -> NormalizedToolResult)?) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    await probe.record(request)
                    if request.messages.last(where: { $0.role == .user })?.text == "Thread request", let execute {
                        for i in 1...2 {
                            let arguments = try JSONEncoder().encode(["text": "Published \(i)"])
                            let result = try await execute(.init(id: ToolCallID(rawValue: "thread-\(i)"), name: "SendMessage", argumentsJSON: arguments))
                            await probe.record(result)
                        }
                    } else { continuation.yield(.textDelta("Plain response")) }
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Direct thread submission", .serialized, .timeLimit(.minutes(1)))
@MainActor struct DirectThreadAppTests {
    private func finish(_ model: AppModel, id: UUID) async throws {
        for _ in 0..<600 {
            if !model.running.contains(id) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Direct turn did not finish")
    }

    @Test(arguments: [false, true], [false, true]) func threadInputAndOutputsPersistInTheOriginalConversation(tool: Bool, oldRoot: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-direct-thread-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let probe = DirectThreadProbe()
        await model.registry.register(DirectThreadProvider(tools: tool, probe: probe))
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[index].providerID = "direct-thread-fixture"
        model.conversations[index].modelID = "test"
        await model.refreshModels()
        model.draft = "Seed"; model.send()
        try await finish(model, id: id)
        let original = try #require(model.conversations.first(where: { $0.id == id })?.messages.first { $0.role == .user })
        if oldRoot {
            let current = try #require(model.conversations.firstIndex(where: { $0.id == id }))
            model.conversations[current].messages.append(contentsOf: (0..<45).map { .init(role: .assistant, text: "Later context \($0)") })
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            try await store.upsert(model.conversations[current], replacingLoadedMessageIDs: [], historyComplete: true)
        }
        model.beginThread(to: original.id)
        #expect(model.replyingInThread && model.replyingToMessageID == original.id)
        model.selection = nil
        #expect(!model.replyingInThread && model.replyingToMessageID == nil)
        model.selection = id
        model.beginThread(to: original.id)
        var imageBytes: Data?
        if oldRoot {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
            imageBytes = try #require(bitmap.representation(using: .png, properties: [:]))
            let file = root.appending(path: "thread.png")
            try #require(imageBytes).write(to: file)
            await model.importAttachments([file])?.value
            #expect(model.pendingAttachments.count == 1)
        }
        model.draft = "Thread request"; model.send()
        try await finish(model, id: id)
        let conversation = try #require(model.conversations.first(where: { $0.id == id }))
        let input = try #require(conversation.messages.first { $0.text == "Thread request" })
        #expect(input.branched && input.replyToMessageID == original.id)
        let outputs = conversation.messages.filter { $0.role == .assistant && $0.branched }
        #expect(outputs.count == (tool ? 2 : 1))
        #expect(outputs.allSatisfy { $0.replyToMessageID == original.id })
        let errors = await probe.errors
        #expect(errors == (tool ? [false, false] : []))
        let requests = await probe.requests
        #expect(requests.contains { $0.messages.contains { $0.text.contains("selected this earlier message as the thread root") && $0.text.contains(original.id.uuidString) } })
        if let imageBytes {
            #expect(requests.contains { $0.attachmentsByMessageID[input.id]?.contains { $0.data == imageBytes } == true })
            #expect(input.attachments.count == 1)
        }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let saved = try #require(try await store.conversation(id: id))
        expectNoDifference(saved.messages.map(\.branched), conversation.messages.map(\.branched))
        expectNoDifference(saved.messages.map(\.replyToMessageID), conversation.messages.map(\.replyToMessageID))
        model.beginReply(to: original.id)
        #expect(!model.replyingInThread)
        model.cancelReply()
        #expect(model.replyingToMessageID == nil && !model.replyingInThread)
    }
}
