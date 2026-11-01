import AppKit
import Foundation
import Testing
import CustomDump
import FiliconDomain
import FiliconAppServices
import FiliconProviderKit
import FiliconPersistence
@testable import Filicon

private actor DirectThreadProbe {
    private(set) var requests: [InferenceRequest] = []
    private(set) var errors: [Bool] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
    func record(_ result: NormalizedToolResult) { errors.append(result.isError) }
}

private actor ThreadStreamingGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        entered = true
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private struct ControlledThreadProvider: AIProvider {
    let gate: ThreadStreamingGate
    let descriptor = ProviderDescriptor(id: "thread-controlled", displayName: "Controlled thread", requiresAPIKey: false, supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await gate.wait()
                guard !Task.isCancelled else { continuation.finish(); return }
                continuation.yield(.textDelta("STREAMED ANSWER"))
                continuation.yield(.completed(.stop))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct ControlledThreadToolProvider: InteractiveToolProvider {
    let gate: ThreadStreamingGate
    let descriptor = ProviderDescriptor(id: "thread-controlled", displayName: "Controlled thread", requiresAPIKey: false, supportsToolCalling: true)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> { AsyncThrowingStream { $0.finish() } }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await gate.wait()
                do {
                    let arguments = try JSONEncoder().encode(["text": "STREAMED ANSWER"])
                    _ = try await executeTool(.init(id: ToolCallID(rawValue: "controlled-thread-send"), name: "SendMessage", argumentsJSON: arguments))
                    continuation.yield(.completed(.stop))
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private final class DirectThreadCommitFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        let fail = lock.withLock {
            guard armed, point == .afterCommitDatabase else { return false }
            armed = false; return true
        }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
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

    @Test(arguments: ["root", "reply", "delete", "tool", "localReaction"])
    func streamingThreadPreservesConcurrentEdits(change: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-stream-conflict-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = ChatMessage(role: .user, text: "ROOT")
        let previous = ChatMessage(role: .assistant, text: "Previous reply", replyToMessageID: root.id, branched: true)
        let conversation = Conversation(providerID: "thread-controlled", modelID: "test", messages: [root, previous])
        let external = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await external.save([conversation])
        let gate = ThreadStreamingGate()
        defer { Task { await gate.release() } }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        if change == "tool" { await model.registry.register(ControlledThreadToolProvider(gate: gate)) }
        else { await model.registry.register(ControlledThreadProvider(gate: gate)) }
        await model.bootstrap(); await model.refreshModels()
        #expect(model.selection == conversation.id)
        await model.loadDirectThreadDraft(conversationID: conversation.id, rootID: root.id, generation: model.directReferenceGeneration)
        model.setDirectThreadDraft("THREAD REQUEST", conversationID: conversation.id, rootID: root.id)
        model.sendDirectThreadMessage(conversationID: conversation.id, rootID: root.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while await !gate.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.entered)
        if change == "localReaction" {
            model.toggleReaction(messageID: root.id, emoji: "👍")
            while ContinuousClock.now < deadline {
                if try await external.conversation(id: conversation.id)?.messages.first(where: { $0.id == root.id })?.reactions.isEmpty == false { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(try await external.conversation(id: conversation.id)?.messages.first(where: { $0.id == root.id })?.reactions.isEmpty == false)
        } else {
            var updated = try #require(try await external.conversation(id: conversation.id))
            let loadedIDs = Set(updated.messages.map(\.id))
            if change == "delete" { _ = updated.deleteMessage(id: previous.id) }
            else {
                let target = change == "root" ? root.id : previous.id
                updated.messages[try #require(updated.messages.firstIndex { $0.id == target })].text = "EXTERNAL EDIT"
            }
            try await external.upsert(updated, replacingLoadedMessageIDs: loadedIDs, historyComplete: true)
        }
        await gate.release(); try await finish(model, id: conversation.id)
        let saved = try #require(try await external.conversation(id: conversation.id))
        if change == "localReaction" {
            #expect(saved.messages.contains { $0.text == "STREAMED ANSWER" }, "Error: \(model.errorMessage ?? "none"); saved: \(saved.messages.map(\.text)); live: \(model.selectedConversation?.messages.map(\.text) ?? [])")
            #expect(saved.messages.first(where: { $0.id == root.id })?.reactions.isEmpty == false)
        } else {
            #expect(!saved.messages.contains { $0.text == "STREAMED ANSWER" })
            if change == "delete" { #expect(!saved.messages.contains { $0.id == previous.id }) }
            else { #expect(saved.messages.contains { $0.text == "EXTERNAL EDIT" }) }
            #expect(model.errorMessage != nil)
            model.toggleReaction(messageID: root.id, emoji: "👍")
            try await Task.sleep(for: .milliseconds(100))
            let later = try #require(try await external.conversation(id: conversation.id))
            if change == "delete" { #expect(!later.messages.contains { $0.id == previous.id }) }
            else { #expect(later.messages.contains { $0.text == "EXTERNAL EDIT" }) }
        }
    }

    @Test func threadAttachmentDraftSurvivesReopening() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-reopen-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await first.bootstrap()
        await first.registry.register(DirectThreadProvider(tools: false, probe: DirectThreadProbe()))
        let id = try #require(first.selection)
        let ci = try #require(first.conversations.firstIndex(where: { $0.id == id }))
        first.conversations[ci].providerID = "direct-thread-fixture"; first.conversations[ci].modelID = "test"
        await first.refreshModels()
        first.draft = "ROOT"; first.send(); try await finish(first, id: id)
        let root = try #require(first.selectedConversation?.messages.first { $0.text == "ROOT" })
        await first.loadDirectThreadDraft(conversationID: id, rootID: root.id, generation: first.directReferenceGeneration)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
        let file = directory.appending(path: "draft.png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        await first.importDirectThreadAttachments([file], conversationID: id, rootID: root.id)?.value
        #expect(first.directThreadAttachments[id]?[root.id]?.count == 1)

        let reopened = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await reopened.bootstrap()
        #expect(reopened.selection == id)
        await reopened.loadDirectThreadDraft(conversationID: id, rootID: root.id, generation: reopened.directReferenceGeneration)
        #expect(reopened.directThreadAttachments[id]?[root.id]?.map(\.filename) == ["draft.png"])
    }

    @Test func deletingRootCompletesAnInterruptedSavedAttachment() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-delete-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(DirectThreadProvider(tools: false, probe: DirectThreadProbe()))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "direct-thread-fixture"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        model.draft = "ROOT"; model.send(); try await finish(model, id: id)
        let root = try #require(model.conversations[ci].messages.first { $0.text == "ROOT" })
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachment-index.sqlite"))
        let lifecycle = AttachmentLifecycle(store: AttachmentStore(rootURL: directory.appending(path: "attachments")), references: references)
        let scope = DirectThreadDraftAttachmentScope(accountID: "local", conversationID: id, rootID: root.id)
        let upload = try await lifecycle.stage(data: Data("saved reply attachment".utf8), filename: "reply.txt", declaredMIMEType: "text/plain")
        #expect(try await lifecycle.pinDirectThreadDraftUpload(upload, scope: scope))
        let reply = ChatMessage(role: .user, text: "SAVED REPLY", attachments: [upload.metadata], replyToMessageID: root.id, branched: true)
        try await lifecycle.reserveDirectThreadDraftSend(scope: scope, uploads: [upload], messageID: reply.id)
        model.conversations[ci].messages.append(reply)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([model.conversations[ci]])
        model.deleteMessage(id: root.id)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await references.referenceCount(blobID: upload.metadata.id) == 1,
               try await store.conversation(id: id)?.messages.contains(where: { $0.id == root.id }) == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 1)
        #expect(try await references.uploads().isEmpty)
        let saved = try #require(try await store.conversation(id: id))
        #expect(!saved.messages.contains { $0.id == root.id })
        #expect(saved.messages.contains { $0.id == reply.id && $0.attachments.map(\.id) == [upload.metadata.id] })
    }

    @Test(arguments: ["reply", "deletedRoot", "editedRoot", "editedReply"]) func staleThreadSendPreservesAnotherHostsReplyAndTheLocalDraft(change: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-other-host-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = DirectThreadProbe()
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(DirectThreadProvider(tools: false, probe: probe))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "direct-thread-fixture"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        model.draft = "ROOT"; model.send(); try await finish(model, id: id)
        let root = try #require(model.conversations[ci].messages.first { $0.text == "ROOT" })
        await model.loadDirectThreadDraft(conversationID: id, rootID: root.id, generation: model.directReferenceGeneration)
        let external = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        var saved = try #require(try await external.conversation(id: id))
        let loadedIDs = Set(saved.messages.map(\.id))
        if change == "reply" { saved.messages.append(.init(role: .user, text: "OTHER HOST REPLY", replyToMessageID: root.id, branched: true)) }
        else if change == "deletedRoot" { _ = saved.deleteMessage(id: root.id) }
        else if change == "editedRoot" { saved.messages[try #require(saved.messages.firstIndex { $0.id == root.id })].text = "OTHER HOST EDIT" }
        else { saved.messages[try #require(saved.messages.firstIndex { $0.role == .assistant })].text = "OTHER HOST EDIT" }
        try await external.upsert(saved, replacingLoadedMessageIDs: loadedIDs, historyComplete: true)
        let priorRequests = await probe.requests.count
        model.setDirectThreadDraft("LOCAL UNSENT DRAFT", conversationID: id, rootID: root.id)
        model.sendDirectThreadMessage(conversationID: id, rootID: root.id)
        try await finish(model, id: id)
        #expect(model.directThreadDrafts[id]?[root.id] == "LOCAL UNSENT DRAFT")
        #expect(model.errorMessage != nil)
        #expect(await probe.requests.count == priorRequests)
        let durable = try #require(try await external.conversation(id: id))
        if change == "reply" { #expect(durable.messages.contains { $0.text == "OTHER HOST REPLY" }) }
        else if change == "deletedRoot" { #expect(!durable.messages.contains { $0.id == root.id }) }
        else { #expect(durable.messages.contains { $0.text == "OTHER HOST EDIT" }) }
        #expect(!durable.messages.contains { $0.text == "LOCAL UNSENT DRAFT" })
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

    @Test(arguments: [false, true])
    func independentThreadComposerSendsItsOwnTextAndAttachments(attachmentOnly: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-attachment-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let probe = DirectThreadProbe()
        await model.registry.register(DirectThreadProvider(tools: false, probe: probe))
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[index].providerID = "direct-thread-fixture"
        model.conversations[index].modelID = "test"
        await model.refreshModels()
        model.draft = "ROOT ONE"; model.send(); try await finish(model, id: id)
        model.draft = "ROOT TWO"; model.send(); try await finish(model, id: id)
        let messages = try #require(model.selectedConversation?.messages)
        let first = try #require(messages.first { $0.text == "ROOT ONE" })
        let second = try #require(messages.first { $0.text == "ROOT TWO" })
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let file = root.appending(path: "same.png"); try bytes.write(to: file)
        await model.loadDirectThreadDraft(conversationID: id, rootID: first.id, generation: model.directReferenceGeneration)
        await model.loadDirectThreadDraft(conversationID: id, rootID: second.id, generation: model.directReferenceGeneration)
        await model.importAttachments([file])?.value
        await model.importDirectThreadAttachments([file, file], conversationID: id, rootID: first.id)?.value
        await model.importDirectThreadAttachments([file], conversationID: id, rootID: second.id)?.value
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().count == 3)
        #expect(model.pendingAttachments.count == 1)
        #expect(model.directThreadAttachments[id]?[first.id]?.count == 1)
        #expect(model.directThreadAttachments[id]?[second.id]?.count == 1)
        model.draft = "MAIN DRAFT"
        model.setDirectThreadDraft(attachmentOnly ? "" : "THREAD TEXT", conversationID: id, rootID: first.id)
        if !attachmentOnly {
            model.sendDirectThreadMessage(conversationID: id, rootID: first.id)
            let rootIndex = try #require(model.conversations[index].messages.firstIndex { $0.id == first.id })
            model.conversations[index].messages[rootIndex].text = "CHANGED BEFORE ADMISSION"
            try await finish(model, id: id)
            #expect(model.directThreadDrafts[id]?[first.id] == "THREAD TEXT")
            #expect(model.directThreadAttachments[id]?[first.id]?.count == 1)
            #expect(try await references.uploads().count == 3)
            model.conversations[index].messages[rootIndex] = first
        }
        model.sendDirectThreadMessage(conversationID: id, rootID: first.id)
        try await finish(model, id: id)
        let sent = try #require(model.selectedConversation?.messages.last { $0.role == .user && $0.replyToMessageID == first.id })
        #expect(sent.branched && sent.text == (attachmentOnly ? "" : "THREAD TEXT"))
        #expect(sent.attachments.count == 1)
        #expect(model.draft == "MAIN DRAFT" && model.pendingAttachments.count == 1)
        #expect(model.directThreadAttachments[id]?[first.id]?.isEmpty == true)
        #expect(model.directThreadAttachments[id]?[second.id]?.count == 1)
        #expect((await probe.requests).contains { $0.attachmentsByMessageID[sent.id]?.contains { $0.data == bytes } == true })
        #expect(try await references.uploads().count == 2)
        #expect(try await references.referenceCount(blobID: sent.attachments[0].id) == 1)
        model.removeDirectThreadAttachment(id: sent.attachments[0].id, conversationID: id, rootID: second.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while try await references.uploads().count != 1 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await references.uploads().count == 1)
        model.send(); try await finish(model, id: id)
        let main = try #require(model.selectedConversation?.messages.last { $0.role == .user && $0.text == "MAIN DRAFT" })
        #expect(!main.branched && main.attachments.count == 1)
        #expect(try await references.referenceCount(blobID: sent.attachments[0].id) == 2)
        let saved = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: id))
        #expect(saved.messages.contains { $0.id == sent.id && $0.attachments == sent.attachments && $0.replyToMessageID == first.id })
    }

    @Test func threadAttachmentCommitFailureRemovesOnlyTheFailedMessageReference() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-commit-failure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let fault = DirectThreadCommitFault()
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false, attachmentFaultInjector: { try fault.inject($0) })
        await model.bootstrap(); await model.registry.register(DirectThreadProvider(tools: false, probe: DirectThreadProbe()))
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "direct-thread-fixture"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        model.draft = "ROOT"; model.send(); try await finish(model, id: id)
        let root = try #require(model.selectedConversation?.messages.first { $0.text == "ROOT" })
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
        let file = directory.appending(path: "shared.png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
        await model.loadDirectThreadDraft(conversationID: id, rootID: root.id, generation: model.directReferenceGeneration)
        await model.importAttachments([file])?.value
        await model.importDirectThreadAttachments([file], conversationID: id, rootID: root.id)?.value
        let metadata = try #require(model.pendingAttachments.first)
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachment-index.sqlite"))
        fault.arm()
        model.setDirectThreadDraft("RETRY TEXT", conversationID: id, rootID: root.id)
        model.sendDirectThreadMessage(conversationID: id, rootID: root.id)
        try await finish(model, id: id)
        #expect(model.directThreadDrafts[id]?[root.id] == "RETRY TEXT")
        #expect(model.errorMessage != nil)
        #expect(!(model.selectedConversation?.messages ?? []).contains { $0.text == "RETRY TEXT" })
        #expect(try await references.referenceCount(blobID: metadata.id) == 0)
        #expect(try await references.uploads().count == 1)
        #expect(model.pendingAttachments.map(\.id) == [metadata.id])
        model.draft = "MAIN SEND"; model.send(); try await finish(model, id: id)
        #expect(try await references.referenceCount(blobID: metadata.id) == 1)
        #expect(try await references.uploads().isEmpty)
    }

    @Test func sendingFromSparseThreadHydratesProviderContextAndKeepsReplyTarget() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-sparse-send-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = ChatMessage(role: .user, text: "Original root")
        let unrelated = (0..<150).map { ChatMessage(role: .user, text: "Unrelated \($0)") }
        let branches = (0..<120).map { ChatMessage(role: .assistant, text: "Branch \($0)", replyToMessageID: root.id, branched: true) }
        let chat = Conversation(providerID: "direct-thread-fixture", modelID: "test", messages: [root] + unrelated + branches)
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.save([chat])
        let probe = DirectThreadProbe()
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.registry.register(DirectThreadProvider(tools: false, probe: probe))
        await model.bootstrap(); await model.refreshModels()
        let visible = try #require(model.selectedConversation?.messages.last)
        let resolved = try await model.resolveDirectThread(containing: visible.id, in: chat.id, generation: model.directReferenceGeneration)
        #expect(resolved == root.id && model.selectedConversationHasOlderMessages)
        await model.loadDirectThreadDraft(conversationID: chat.id, rootID: root.id, generation: model.directReferenceGeneration)
        model.setDirectThreadDraft("SPARSE THREAD REQUEST", conversationID: chat.id, rootID: root.id)
        model.sendDirectThreadMessage(conversationID: chat.id, rootID: root.id)
        try await finish(model, id: chat.id)
        let saved = try #require(try await store.conversation(id: chat.id))
        let message = try #require(saved.messages.first { $0.text == "SPARSE THREAD REQUEST" })
        #expect(message.branched && message.replyToMessageID == root.id)
        #expect(saved.messages.contains { $0.text == "Unrelated 0" })
        #expect(!model.selectedConversationHasOlderMessages)
        #expect((await probe.requests).contains { $0.messages.contains { $0.text.contains("selected this earlier message as the thread root") && $0.text.contains(root.id.uuidString) } })
    }
}
