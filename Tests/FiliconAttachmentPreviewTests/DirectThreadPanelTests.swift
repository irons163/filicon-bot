import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconDomain
import FiliconAppServices
import FiliconProviderKit
@testable import Filicon

private struct ThreadWindowProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "thread-window-fixture", displayName: "Thread window fixture", requiresAPIKey: false, supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textDelta("Fixture answer"))
            continuation.yield(.completed(.stop)); continuation.finish()
        }
    }
}

private struct ThreadWindowHost: View {
    @ObservedObject var model: AppModel
    let id: UUID
    var body: some View {
        if let chat = model.conversations.first(where: { $0.id == id }) {
            ChatDetailView(conversation: chat).environmentObject(model)
        }
    }
}

@Suite("Direct thread projection and panel", .serialized, .timeLimit(.minutes(1)))
@MainActor struct DirectThreadPanelTests {
    private func row(_ text: String, id: UUID = UUID(), reply: UUID? = nil, branched: Bool = false) -> ChatMessage {
        .init(id: id, role: .user, text: text, replyToMessageID: reply, branched: branched)
    }

    @Test func branchProjectionExcludesOrdinaryBrokenDuplicateAndCyclicEdges() {
        let root = row("Root"), unrelated = row("Other")
        let ordinary = row("Ordinary reply", reply: root.id)
        let first = row("First", reply: root.id, branched: true)
        let nested = row("Nested", reply: first.id, branched: true)
        let other = row("Other branch", reply: unrelated.id, branched: true)
        let missing = row("Missing", reply: UUID(), branched: true)
        let cyclicID = UUID(), nextID = UUID()
        let cyclic = row("Cycle A", id: cyclicID, reply: nextID, branched: true)
        let cycleNext = row("Cycle B", id: nextID, reply: cyclicID, branched: true)
        let duplicateID = UUID()
        let duplicateA = row("Duplicate A", id: duplicateID, reply: root.id, branched: true)
        let duplicateB = row("Duplicate B", id: duplicateID, reply: root.id, branched: true)
        let ambiguous = row("Ambiguous parent", reply: duplicateID, branched: true)
        let projection = DirectThreadProjection(messages: [root, ordinary, first, unrelated, nested, other, missing, cyclic, cycleNext, duplicateA, duplicateB, ambiguous])
        expectNoDifference(projection.replies(to: root.id).map(\.id), [first.id, nested.id])
        expectNoDifference(projection.replies(to: unrelated.id).map(\.id), [other.id])
        expectNoDifference(projection.root(containing: nested.id), root.id)
        for id in [ordinary.id, missing.id, cyclic.id, cycleNext.id, duplicateID, ambiguous.id] {
            #expect(projection.root(containing: id) == nil)
        }
    }

    @Test func longBranchChainsResolveWithoutRecursion() {
        let root = row("Root")
        var messages = [root], parent = root.id
        for index in 0..<5_000 {
            let child = row("\(index)", reply: parent, branched: true)
            messages.append(child); parent = child.id
        }
        let projection = DirectThreadProjection(messages: messages)
        #expect(projection.replies(to: root.id).count == 5_000)
        #expect(projection.root(containing: parent) == root.id)
    }

    @Test func closeControlRespondsInARealWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("Original"), reply = row("Thread reply")
        let conversation = Conversation(messages: [root, reply])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIAsyncRenderTurn(language: "en") {
            var closed = false
            let view = DirectThreadPanel(conversation: conversation, rootID: root.id, replies: [reply],
                references: nil, referenceGeneration: model.directReferenceGeneration,
                onClose: { closed = true }, onJumpOutside: { _ in })
                .environmentObject(model).environment(\.locale, Locale(identifier: "en"))
            let host = NSHostingView(rootView: view)
            host.frame = .init(x: 0, y: 0, width: 360, height: 520)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(400))
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: 333, y: 496), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(closed)
        }
    }

    @Test(arguments: [false, true]) func threadSummaryOpensTheActualChatPanel(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-chat-window-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("ORIGINAL_ROOT_TEXT")
        let reply = row("BRANCH_TEXT", reply: root.id, branched: true)
        let conversation = Conversation(title: "Thread window", messages: [root, reply])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ChatDetailView(conversation: conversation)
                .environmentObject(model).environment(\.locale, Locale(identifier: "en")))
            let width: CGFloat = compact ? 600 : 960
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: compact ? "direct-thread-main-compact.png" : "direct-thread-main.png"))
            }
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: compact ? 500 : 740, y: 592), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(model.replyingInThread && model.replyingToMessageID == root.id)
            host.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appending(path: compact ? "direct-thread-open-compact.png" : "direct-thread-open.png"))
            }
            model.draft = "Keep this draft"
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: kind, location: .init(x: width - 27, y: 642), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(model.replyingToMessageID == nil && !model.replyingInThread)
            #expect(model.draft == "Keep this draft")
        }
    }

    @Test(arguments: [false, true]) func windowSendsConsecutiveMessagesIntoTheOpenThread(compact: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-window-send-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(ThreadWindowProvider())
        let id = try #require(model.selection)
        let index = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        let root = row("ROOT_MESSAGE"), branch = row("BRANCH_MESSAGE", reply: root.id, branched: true)
        model.conversations[index].title = "Thread window"
        model.conversations[index].providerID = "thread-window-fixture"
        model.conversations[index].modelID = "test"
        model.conversations[index].messages = [root, branch]
        let store = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        try await store.upsert(model.conversations[index], replacingLoadedMessageIDs: [], historyComplete: true)
        await model.refreshModels()
        try await withUIAsyncRenderTurn(language: "en") {
            let width: CGFloat = compact ? 600 : 960
            let host = NSHostingView(rootView: ThreadWindowHost(model: model, id: id).environment(\.locale, Locale(identifier: "en")))
            host.frame = .init(x: 0, y: 0, width: width, height: 720)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host; window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            @MainActor func click(_ point: NSPoint) throws {
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            try click(.init(x: compact ? 500 : 740, y: 592))
            try await Task.sleep(for: .milliseconds(100))
            #expect(model.replyingInThread && model.replyingToMessageID == root.id)
            for text in ["First thread turn", "Second thread turn"] {
                model.draft = text
                try await Task.sleep(for: .milliseconds(100))
                try click(.init(x: compact ? 557 : 835, y: 42))
                let deadline = ContinuousClock.now.advanced(by: .seconds(8))
                while ContinuousClock.now < deadline {
                    let messages = model.conversations.first(where: { $0.id == id })?.messages ?? []
                    if messages.contains(where: { $0.text == text }) && !model.running.contains(id) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                let message = try #require(model.conversations.first(where: { $0.id == id })?.messages.first(where: { $0.text == text }))
                #expect(message.branched && message.replyToMessageID == root.id)
            }
            let saved = try #require(try await store.conversation(id: id))
            #expect(saved.messages.filter { $0.text.hasSuffix("thread turn") }.allSatisfy { $0.branched && $0.replyToMessageID == root.id })
        }
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func panelAndThreadSummaryRenderInSevenLanguages(language: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "direct-thread-panel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false)
        let root = row("The original discussion message.")
        let child = row("A longer thread reply for layout and accessibility.", reply: root.id, branched: true)
        let conversation = Conversation(messages: [root, child])
        model.conversations = [conversation]; model.selection = conversation.id
        try await withUIRenderTurn(language: language) {
            if language != "en" {
                for key in ["View thread", "Close thread", "Thread message"] { #expect(FiliconLocalization.string(key) != key) }
            }
            for dark in [false, true] {
                let view = DirectThreadPanel(conversation: conversation, rootID: root.id, replies: [child],
                    references: nil, referenceGeneration: model.directReferenceGeneration, onClose: {}, onJumpOutside: { _ in })
                    .environmentObject(model).environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 360, height: 520)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                #expect(try #require(bitmap.representation(using: .png, properties: [:])).count > 1_000)
            }
        }
    }
}
