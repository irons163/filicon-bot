import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor GroupReplyAppProbe {
    var requests: [InferenceRequest] = []
    var receipts: [GroupReplySavedReceipt] = []
    func record(_ request: InferenceRequest) -> Int { requests.append(request); return requests.count }
    func record(_ receipt: GroupReplySavedReceipt) { receipts.append(receipt) }
}

private actor GroupReplyReminderGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    func wait() async { entered = true; if !opened { await withCheckedContinuation { continuation = $0 } } }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}

private struct GroupReplySavedReceipt: Decodable, Equatable, Sendable {
    let messageID: UUID
    let shortAddress: String
    static func decode(_ result: NormalizedToolResult) throws -> Self {
        #expect(!result.isError)
        let text = result.content.compactMap { if case .text(let text) = $0 { return text }; return nil }.joined()
        let start = try #require(text.range(of: " Saved message receipt: "))
        let end = try #require(text[start.upperBound...].firstIndex(of: "}"))
        return try JSONDecoder().decode(Self.self, from: Data(text[start.upperBound...end].utf8))
    }
}

private struct GroupReplyReceiptLoopProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "group-reply-fixture", displayName: "Replies", requiresAPIKey: false)
    let probe: GroupReplyAppProbe
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let step = await probe.record(request)
                    let call: NormalizedToolCall
                    if step == 1 {
                        call = try .init(id: "first", name: "SendMessage", argumentsJSON: Data(#"{"text":"Progress"}"#.utf8))
                    } else if step == 2 {
                        let result = try #require(request.toolExchanges.last?.results.first)
                        let receipt = try GroupReplySavedReceipt.decode(result)
                        await probe.record(receipt)
                        #expect(request.messages.contains { $0.role == .system && $0.text.contains("Reply directory:") && $0.text.contains(receipt.messageID.uuidString) })
                        call = try .init(id: "second", name: "SendMessage", argumentsJSON: JSONEncoder().encode([
                            "text": "Details", "reply_to": receipt.shortAddress
                        ]))
                    } else {
                        expectNoDifference(step, 3)
                        let receipt = try GroupReplySavedReceipt.decode(try #require(request.toolExchanges.last?.results.first))
                        await probe.record(receipt)
                        continuation.yield(.textDelta("Ignored final fallback"))
                        continuation.yield(.completed(.stop)); continuation.finish(); return
                    }
                    continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                    continuation.yield(.toolCallCompleted(call))
                    continuation.yield(.completed(.toolUse)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private func publishReplyFixture(_ text: String, using execute: @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async throws -> String {
    let result = try await execute(.init(id: "fixture-report", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": text])))
    #expect(!result.isError)
    return "PRIVATE FINAL"
}

private struct GroupReplyAppProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "group-reply-fixture", displayName: "Replies", requiresAPIKey: false)
    let run: @Sendable (InferenceRequest, @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) async throws -> String
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .image]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { $0.finish(throwing: ProviderError.invalidResponse) }
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.textDelta(try await run(request, executeTool)))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Group reply app integration", .timeLimit(.minutes(1)))
@MainActor struct GroupReplyAppTests {
    @Test(arguments: [(false, false), (false, true), (true, false), (true, true)], [false, true])
    func humanReplyKeepsMentionsReceiptsAndQuestionSuspension(input: (Bool, Bool), branched: Bool) async throws {
        let (imageInput, question) = input
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-human-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        await model.registry.register(GroupReplyAppProvider { _, execute in try await publishReplyFixture("Design proposal", using: execute) })
        await model.sendGroupMessage(groupID: group.id, text: "@Designer propose a design")
        let original = try #require(model.groupMessages[group.id]?.first { $0.senderID == designer.id && $0.text == "Design proposal" })
        var images: [AttachmentMetadata] = []
        if imageInput {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
            let file = root.appending(path: "reply.png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
            images = try await model.importAgentMessageImages([file])
        }
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            let count = await probe.record(request)
            expectNoDifference(count, 1)
            #expect(request.messages.first?.text.contains(engineer.id.uuidString) == true)
            #expect(request.messages.contains { $0.text.contains("The user selected this earlier message") && $0.text.contains(original.id.uuidString) })
            #expect(request.messages.contains { $0.text.contains("Omitted reply_to automatically replies") })
            expectNoDifference(request.attachmentsByMessageID.isEmpty, !imageInput)
            let call = try NormalizedToolCall(id: "reply", name: "SendMessage", argumentsJSON: Data((question
                ? #"{"type":"widget","widget":{"prompt":"Proceed?","options":[{"label":"Continue"}]}}"#
                : #"{"text":"Engineering review"}"#).utf8))
            do {
                await probe.record(try GroupReplySavedReceipt.decode(try await execute(call)))
                #expect(!question)
            } catch let suspension as ToolTurnSuspension {
                await probe.record(try GroupReplySavedReceipt.decode(suspension.result))
                #expect(question); throw suspension
            }
            return "Must not duplicate the published text"
        })
        var posted = false
        await model.sendGroupMessage(groupID: group.id, text: "@Engineer review this", images: images, replyToMessageID: original.id, branched: branched) { posted = true }
        #expect(posted && model.errorMessage == nil && model.runningGroups.isEmpty)
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        let history = model.groupMessages[group.id, default: []]
        let human = try #require(history.last { $0.senderID == nil })
        expectNoDifference(human.replyToMessageID, original.id)
        expectNoDifference(human.branched, branched ? true : nil)
        #expect(human.questionReplyTo == nil)
        let receipts = await probe.receipts
        let saved = try #require(history.first { $0.id == receipts.first?.messageID })
        expectNoDifference(saved.senderID, engineer.id)
        expectNoDifference(saved.replyToMessageID, human.id)
        expectNoDifference(saved.question?.isPending, question ? true : nil)
        #expect(saved.images == nil)
        let threads = GroupThreadProjection(history: history, groupID: group.id)
        expectNoDifference(threads.root(containing: saved.id), original.id)
        expectNoDifference(threads.attentionRootIDs.contains(original.id), question)
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.groupMessages[group.id, default: []].map(\.replyToMessageID), history.map(\.replyToMessageID))
        expectNoDifference(restored.groupMessages[group.id, default: []].map(\.branched), history.map(\.branched))
        let count = restored.groupMessages[group.id, default: []].count
        var invalidPosted = false
        await restored.sendGroupMessage(groupID: group.id, text: "Must remain a draft", replyToMessageID: UUID()) { invalidPosted = true }
        #expect(!invalidPosted && restored.errorMessage != nil && restored.runningGroups.isEmpty)
        expectNoDifference(restored.groupMessages[group.id, default: []].count, count)
    }

    @Test func selectedOlderMessageIsBoundedContextWithoutLoadingItsImages() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-old-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = AgentProfile(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let group = AgentGroup(name: "Team", memberIDs: [agent.id])
        let original = RoomMessage(groupID: group.id, senderID: nil, text: "Unique old proposal " + String(repeating: "x", count: 5_000),
            images: [.init(id: "not-loaded", filename: "private.png", mimeType: "image/png", byteCount: 1, kind: .image)])
        let middle = (0..<45).map { RoomMessage(groupID: group.id, senderID: nil, text: "Later \($0)") }
        var current = RoomMessage(groupID: group.id, senderID: nil, text: "Review the selected proposal")
        current.replyToMessageID = original.id
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            let quote = try #require(request.messages.first { $0.text.contains("The user selected this earlier message") })
            #expect(quote.text.contains(original.id.uuidString) && quote.text.contains("Unique old proposal"))
            #expect(quote.text.count < 3_000 && !quote.text.contains(original.text))
            #expect(quote.text.contains("omittedImageCount") && request.attachmentsByMessageID.isEmpty)
            return try await publishReplyFixture("Reviewed", using: execute)
        })
        let responder = GroupConversationResponder(groupID: group.id, registry: model.registry,
            coordinator: TurnCoordinator(registry: model.registry, toolCatalog: ToolCatalog()),
            questionAccountID: "local", questionLifetime: AgentPublicationLifetime())
        let context = GroupTurnContext(group: group, members: [.init(agent)], respondingMemberIDs: [agent.id], round: 0, newMessageIDs: [current.id])
        let history = [original] + middle + [current]
        let results = try await responder.respond(agent: agent, history: history,
            context: context,
            onTools: { _ in }, onSavedPublication: { [current] publication in
                expectNoDifference(publication.text, "Reviewed")
                expectNoDifference(publication.replyToMessageID, current.id)
                return nil
            })
        expectNoDifference(results, [])
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func replyComposerPreviewRendersAvailableAndMissingTargets(language: String) async throws {
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                if language != "en" {
                    for key in ["Cancel reply", "Start a thread", "Thread message", "Replies stay in this group. @mentions choose responders; replying is not tool approval."] {
                        #expect(FiliconLocalization.string(key) != key)
                    }
                }
                let original = RoomMessage(groupID: UUID(), senderID: UUID(), text: "Proposal with a long name and enough content to wrap onto multiple lines for review.")
                let host = NSHostingView(rootView: VStack(spacing: 20) {
                    GroupReplyComposerPreview(original: original, author: "Designer", onOpen: {}, onCancel: {})
                    GroupReplyComposerPreview(original: nil, author: "Designer", isThread: true, onOpen: {}, onCancel: {})
                }.padding(16).frame(width: 380).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                expectNoDifference(size.width, 380)
                #expect(size.height > 200 && size.height < 500)
                host.frame = .init(origin: .zero, size: size); host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                    let directory = URL(fileURLWithPath: output)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "group-reply-composer-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    @Test(arguments: ["stop", "account", "members"])
    func automaticThreadPublicationIsRevokedWithItsOrigin(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-auto-thread-stop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [agent.id]))
        let group = try #require(model.groups.first)
        await model.registry.register(GroupReplyAppProvider { _, _ in "PASS" })
        await model.sendGroupMessage(groupID: group.id, text: "Original")
        let original = try #require(model.groupMessages[group.id]?.first { $0.text == "Original" })
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        await model.registry.register(GroupReplyAppProvider { request, execute in
            #expect(request.messages.contains { $0.text.contains("Omitted reply_to automatically replies") })
            signal.yield(()); signal.finish()
            for await _ in blocked { break }
            do {
                let result = try await execute(.init(id: "late", name: "SendMessage", argumentsJSON: Data(#"{"text":"Late automatic publication"}"#.utf8)))
                #expect(result.isError)
            } catch {}
            return "PASS"
        })
        let sending = Task { await model.sendGroupMessage(groupID: group.id, text: "Review this", replyToMessageID: original.id) }
        defer { sending.cancel() }
        var iterator = started.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        if mode == "stop" { await model.stopGroup(id: group.id) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "members" { await model.updateGroupMembers(groupID: group.id, memberIDs: []) }
        release.finish()
        await sending.value
        await model.reloadWorkspaceData()
        let history = model.groupMessages[group.id, default: []]
        #expect(history.allSatisfy { $0.text != "Late automatic publication" })
        expectNoDifference(history.filter { $0.senderID == nil }.map(\.replyToMessageID), [nil, original.id])
        #expect(model.runningGroups.isEmpty)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func foldedExpandedAndPendingThreadsRenderInSevenLanguages(language: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let group = UUID(), agent = AgentProfile(name: "Designer", providerID: "fixture", modelID: "test")
        let original = RoomMessage(groupID: group, senderID: nil, text: "Review the layout")
        var reply = RoomMessage(groupID: group, senderID: agent.id, text: "Use consistent spacing and clear focus indicators.")
        reply.replyToMessageID = original.id
        var question = RoomMessage(groupID: group, senderID: agent.id, text: "Continue with this layout?")
        question.replyToMessageID = reply.id
        question.question = .init(question: try AgentQuestion.parse(Data(#"{"prompt":"Continue with this layout?","options":[{"label":"Continue"},{"label":"Revise"}]}"#.utf8)), accountID: "local", memberIDs: [agent.id])
        let regular = GroupThreadProjection(history: [original, reply], groupID: group)
        let pending = GroupThreadProjection(history: [original, reply, question], groupID: group)
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                if language != "en" {
                    for key in ["1 reply in thread", "{0} replies in thread", "Expanded", "Collapsed",
                                "Hide thread replies", "Show thread replies", "Kept open while a question or tool is pending."] {
                        #expect(FiliconLocalization.string(key) != key)
                    }
                }
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 14) {
                    GroupMessageBubble(message: original, agent: nil, onReaction: {})
                    GroupReplyThread(replies: regular.replies(to: original.id), expanded: false,
                                     needsAttention: false, onToggle: {}) { message in
                        GroupMessageBubble(message: message, agent: agent, onReaction: {})
                    }
                    Divider()
                    GroupReplyThread(replies: regular.replies(to: original.id), expanded: true,
                                     needsAttention: false, onToggle: {}) { message in
                        GroupMessageBubble(message: message, agent: agent, replySource: original, replyAuthor: l10n("You"), onReaction: {})
                    }
                    Divider()
                    // Even a collapsed-state caller cannot hide a pending card.
                    GroupReplyThread(replies: pending.replies(to: original.id), expanded: false,
                                     needsAttention: true, onToggle: {}) { message in
                        GroupMessageBubble(message: message, agent: agent, questionEnabled: true,
                            replySource: message.id == question.id ? reply : original,
                            replyAuthor: message.id == question.id ? agent.name : l10n("You"), onReaction: {})
                    }
                }.padding(16).frame(width: 380).background(FiliconTheme.canvas)
                    .environmentObject(model)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                expectNoDifference(size.width, 380)
                #expect(size.height > 600 && size.height < 1_400)
                host.frame = .init(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                    let directory = URL(fileURLWithPath: output)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "group-thread-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    @Test func streamingToolLoopRefreshesReceiptDirectoryAndPersistsChainedReplies() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-receipt-loop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [agent.id]))
        let group = try #require(model.groups.first)
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyReceiptLoopProvider(probe: probe))
        await model.sendGroupMessage(groupID: group.id, text: "Review this")
        #expect(model.errorMessage == nil && model.runningGroups.isEmpty)
        let receipts = await probe.receipts
        try #require(receipts.count == 2)
        expectNoDifference(receipts.map(\.shortAddress), ["t0s0", "t0s1"])
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        let history = restored.groupMessages[group.id, default: []]
        let replies = history.filter { !$0.text.isEmpty && $0.senderID == agent.id }
        expectNoDifference(replies.map(\.id), receipts.map(\.messageID))
        expectNoDifference(replies.map(\.shortAddress), receipts.map { Optional($0.shortAddress) })
        expectNoDifference(replies.map(\.replyToMessageID), [nil, receipts[0].messageID])
        #expect(model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func interactiveReceiptSupportsSameTurnTextAndQuestionsWithOrWithoutInputImages(imageInput: Bool, question: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-receipt-interactive-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [agent.id]))
        let group = try #require(model.groups.first)
        var images: [AttachmentMetadata] = []
        if imageInput {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
            let file = root.appending(path: "input.png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
            images = try await model.importAgentMessageImages([file])
        }
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            let requestCount = await probe.record(request)
            expectNoDifference(requestCount, 1)
            let first = try GroupReplySavedReceipt.decode(try await execute(.init(id: "first", name: "SendMessage",
                argumentsJSON: Data(#"{"text":"Proposal"}"#.utf8))))
            await probe.record(first)
            let raw: [String: Any] = question
                ? ["type": "widget", "widget": ["prompt": "Review this?", "options": [["label": "Continue"]]], "reply_to": first.shortAddress]
                : ["text": "Review [my proposal](sand-msg:\(first.shortAddress))", "reply_to": first.messageID.uuidString]
            let call = try NormalizedToolCall(id: "second", name: "SendMessage", argumentsJSON: JSONSerialization.data(withJSONObject: raw))
            do {
                let second = try GroupReplySavedReceipt.decode(try await execute(call))
                #expect(!question)
                await probe.record(second)
            } catch let suspension as ToolTurnSuspension {
                #expect(question)
                await probe.record(try GroupReplySavedReceipt.decode(suspension.result))
                throw suspension
            }
            return "Ignored final fallback"
        })
        await model.sendGroupMessage(groupID: group.id, text: "Review this", images: images)
        #expect(model.errorMessage == nil && model.runningGroups.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        let receipts = await probe.receipts
        try #require(receipts.count == 2)
        expectNoDifference(receipts.map(\.shortAddress), ["t0s0", "t0s1"])
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        let history = restored.groupMessages[group.id, default: []]
        let replies = history.filter { !$0.text.isEmpty && $0.senderID == agent.id }
        expectNoDifference(replies.map(\.id), receipts.map(\.messageID))
        expectNoDifference(replies.map(\.replyToMessageID), [nil, receipts[0].messageID])
        expectNoDifference(replies.last?.question?.isPending, question ? true : nil)
        #expect(replies.allSatisfy { $0.images == nil }) // An input image is not publication approval.
        if !question {
            let directory = GroupMessageReferenceDirectory(history: history, groupID: group.id)
            expectNoDifference(directory.target(for: URL(string: "sand-msg:\(receipts[0].shortAddress)")!, from: receipts[1].messageID), receipts[0].messageID)
        }
    }

    @Test func inlineReferencePublishesAndReopensWithoutQuotingRoutingOrApproval() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-inline-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        await model.registry.register(GroupReplyAppProvider { _, execute in try await publishReplyFixture("Design proposal", using: execute) })
        await model.sendGroupMessage(groupID: group.id, text: "@Designer propose a layout")
        let original = try #require(model.groupMessages[group.id]?.first { $0.senderID == designer.id && $0.text == "Design proposal" })
        let address = try #require(original.shortAddress)
        let text = "Review [the design proposal](sand-msg:\(address)) before implementation."
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            guard await probe.record(request) == 1 else { return "PASS" }
            #expect(request.messages.contains { $0.text.contains("[descriptive label](sand-msg:<shortAddress>)") })
            let call = try NormalizedToolCall(id: "inline-reference", name: "SendMessage", argumentsJSON: JSONEncoder().encode(["text": text]))
            #expect(try await !execute(call).isError)
            return "Do not repeat this final text"
        })
        await model.sendGroupMessage(groupID: group.id, text: "@Engineer link the proposal")
        let response = try #require(model.groupMessages[group.id]?.first { $0.text == text })
        expectNoDifference(response.senderID, engineer.id)
        #expect(response.replyToMessageID == nil && response.questionReplyTo == nil && response.question == nil)
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.errorMessage == nil)
        #expect(await probe.requests.allSatisfy { $0.messages.first?.text.contains(engineer.id.uuidString) == true })
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        let history = restored.groupMessages[group.id, default: []]
        expectNoDifference(history.first { $0.id == response.id }?.text, text)
        #expect(history.allSatisfy { $0.text != "Do not repeat this final text" })
        let directory = GroupMessageReferenceDirectory(history: history, groupID: group.id)
        expectNoDifference(directory.target(for: URL(string: "sand-msg:\(address)")!, from: response.id), original.id)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func inlineReferencesRenderInSevenLanguagesAndBothAppearances(language: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-inline-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let group = UUID()
        let agent = AgentProfile(name: "Designer", providerID: "fixture", modelID: "test")
        var original = RoomMessage(groupID: group, senderID: nil, text: "Earlier request")
        original.shortAddress = "t0u"
        let response = RoomMessage(groupID: group, senderID: agent.id,
            text: "Review [the earlier request / 原始需求](sand-msg:t0u) and [an unavailable reference](sand-msg:t9u).\n\n`[code stays literal](sand-msg:t0u)`\n\n**This is navigation, not approval.**")
        let directory = GroupMessageReferenceDirectory(history: [original, response], groupID: group)
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: GroupMessageBubble(message: response, agent: agent,
                    inlineReferences: directory, onShowReply: { _ in }, onReaction: {})
                    .padding(16).frame(width: 380).background(FiliconTheme.canvas)
                    .environmentObject(model)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                expectNoDifference(size.width, 380)
                #expect(size.height > 120 && size.height < 480)
                host.frame = .init(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                    let directory = URL(fileURLWithPath: output)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "inline-reference-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func quotedReplyPersistsWithoutChangingRecipientsOrQuestionState(shortAddress: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-reply-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Review team", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        let initial = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            guard await initial.record(request) == 1 else { return "PASS" }
            return try await publishReplyFixture("Design proposal for review", using: execute)
        })
        await model.sendGroupMessage(groupID: group.id, text: "@Designer propose a design")
        let source = try #require(model.groupMessages[group.id]?.first(where: { $0.senderID == designer.id && $0.text == "Design proposal for review" }))
        let target = shortAddress ? try #require(source.shortAddress) : source.id.uuidString
        expectNoDifference(source.shortAddress, "t0s0")
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            guard await probe.record(request) == 1 else { return "PASS" }
            #expect(request.messages.first?.text.contains(engineer.id.uuidString) == true)
            #expect(request.messages.contains { $0.text.contains("Reply directory:") && $0.text.contains(source.id.uuidString) })
            let call = try NormalizedToolCall(id: "reply", name: "SendMessage", argumentsJSON: JSONEncoder().encode([
                "text": "@everyone the proposal is ready for review", "reply_to": target
            ]))
            let result = try await execute(call)
            #expect(!result.isError)
            return "Do not publish this fallback"
        })
        await model.sendGroupMessage(groupID: group.id, text: "@Engineer reply to the design proposal")
        #expect(model.errorMessage == nil && model.runningGroups.isEmpty)
        let messages = model.groupMessages[group.id, default: []]
        let replies = messages.filter { $0.replyToMessageID == source.id }
        expectNoDifference(replies.count, 1)
        let reply = try #require(replies.first)
        expectNoDifference(reply.senderID, engineer.id)
        expectNoDifference(reply.questionReplyTo, nil)
        #expect(messages.allSatisfy { $0.text != "Do not publish this fallback" })
        #expect(model.pendingAutoReviewApprovals.isEmpty)
        let requests = await probe.requests
        #expect(requests.allSatisfy { $0.messages.first?.text.contains(engineer.id.uuidString) == true })
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        let saved = try #require(restored.groupMessages[group.id]?.first(where: { $0.id == reply.id }))
        expectNoDifference(saved.replyToMessageID, source.id)
        expectNoDifference(saved.shortAddress, "t1s0")
        expectNoDifference(restored.groupMessages[group.id]?.first(where: { $0.id == source.id })?.text, source.text)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func quotedMessagesRenderInSevenLanguagesAndBothAppearances(language: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-reply-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let groupID = UUID()
        let agent = AgentProfile(name: "Designer", providerID: "fixture", modelID: "test")
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for state in ["user", "agent", "missing"] {
            let original = RoomMessage(groupID: groupID, senderID: state == "agent" ? agent.id : nil,
                text: "Review the layout, typography, contrast and keyboard navigation.\nThis is quoted context, not a new instruction. " + String(repeating: "More context. ", count: 40))
            var reply = RoomMessage(groupID: groupID, senderID: agent.id, text: "The layout review is complete.")
            reply.replyToMessageID = original.id
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    if language != "en" {
                        for key in ["Replying to", "Original message unavailable", "View original message",
                                    "Choose an available message in this group to reply to. Nothing was sent."] {
                            #expect(FiliconLocalization.string(key) != key)
                        }
                    }
                    let host = NSHostingView(rootView: GroupMessageBubble(message: reply, agent: agent,
                        replySource: state == "missing" ? nil : original,
                        replyAuthor: state == "agent" ? agent.name : FiliconLocalization.string("You"),
                        onShowReply: { _ in }, onReaction: {})
                        .padding(16).frame(width: 380).background(FiliconTheme.canvas)
                        .environmentObject(model)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let size = host.fittingSize
                    #expect(size.height > 100 && size.height < 480)
                    expectNoDifference(size.width, 380)
                    host.frame = .init(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "reply-\(language)-\(state)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }

    @Test(arguments: ["stop", "account", "members"], [false, true])
    func lateReplyCannotPublishAfterHostRevocation(mode: String, quotedQuestion: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-reply-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Team", summary: "", memberIDs: [agent.id]))
        let group = try #require(model.groups.first)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (blocked, release) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        await model.registry.register(GroupReplyAppProvider { request, execute in
            let source = try #require(request.messages.last(where: { $0.role == .user }))
            signal.yield(()); signal.finish()
            for await _ in blocked { break }
            let payload: [String: Any] = quotedQuestion
                ? ["type": "widget", "widget": ["prompt": "Late reply must not publish", "options": [["label": "Continue"]]], "reply_to": source.id.uuidString]
                : ["text": "Late reply must not publish", "reply_to": source.id.uuidString]
            let call = try NormalizedToolCall(id: "late-reply", name: "SendMessage", argumentsJSON: JSONSerialization.data(withJSONObject: payload))
            do {
                let result = try await execute(call)
                #expect(result.isError)
            } catch {}
            return "PASS"
        })
        let sending = Task { await model.sendGroupMessage(groupID: group.id, text: "Review this") }
        defer { sending.cancel() }
        var iterator = started.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        if mode == "stop" { await model.stopGroup(id: group.id) }
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "members" { await model.updateGroupMembers(groupID: group.id, memberIDs: []) }
        release.finish()
        await sending.value
        await model.reloadWorkspaceData()
        #expect(model.groupMessages[group.id, default: []].allSatisfy { $0.replyToMessageID == nil && $0.text != "Late reply must not publish" })
        #expect(model.runningGroups.isEmpty)
    }

    @Test(arguments: ["draft", "pass", "silent", "published", "other-tool"])
    func delegatedPeerDraftCanBePublishedInTheOriginalGroup(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-delegated-group-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let sender = try await agents.create(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let peer = try await agents.create(name: "Designer", providerID: "group-reply-fixture", modelID: "test")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [sender.id, peer.id])
        let audience = try await groups.audience(groupID: group.id, senderID: sender.id)
        let incoming = RoomMessage(groupID: group.id, senderID: sender.id, text: "Please review the layout")
        try await groups.postAgentMessage(incoming, audience: audience, lifetime: .init())
        _ = try #require(await groups.messages(groupID: group.id).first { $0.id == incoming.id })
        let registry = ProviderRegistry(), probe = GroupReplyAppProbe()
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog())
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "mailbox.json"))
        let originID = UUID()
        let session = AgentMessagingSession(originConversationID: originID, agents: agents, messenger: messenger,
            registry: registry, coordinator: coordinator, groups: groups)
        await registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            let reminder = request.messages.contains { $0.text.contains("host-bound group delegation reminder") }
            if reminder {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.assistantText == "PRIVATE_DELEGATED_DRAFT" })
                return try await publishReplyFixture("Reviewed layout", using: execute)
            }
            if mode == "published" { return try await publishReplyFixture("Already published", using: execute) }
            if mode == "other-tool" {
                do {
                    let call = try NormalizedToolCall(id: "invalid-delegation", name: "SendToAgent",
                        argumentsJSON: JSONEncoder().encode(["recipientID": UUID().uuidString, "message": "fixture"]))
                    #expect(try await execute(call).isError)
                } catch {}
            }
            if mode == "pass" { return "PASS" }
            if mode == "silent" { return "" }
            return "PRIVATE_DELEGATED_DRAFT"
        })
        let produced = try await groups.run(groupID: group.id,
            responder: GroupConversationResponder(groupID: group.id, registry: registry, coordinator: coordinator,
                messaging: session, delegatedMessage: incoming, toolScopeID: originID),
            delegatedAudience: audience, delegatedSenderID: sender.id)
        let reminders = await probe.requests.filter { $0.messages.contains { $0.text.contains("host-bound group delegation reminder") } }
        expectNoDifference(reminders.count, mode == "draft" ? 1 : 0)
        expectNoDifference(produced.map(\.text), mode == "draft" ? ["Reviewed layout"] : mode == "published" ? ["Already published"] : [])
        #expect(produced.allSatisfy { $0.senderID == peer.id })
        let reopened = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let persisted = await reopened.messages(groupID: group.id)
        #expect(!persisted.contains { $0.text.contains("PRIVATE_DELEGATED_DRAFT") || $0.text.contains("host-bound group delegation reminder") })
        if mode == "draft" { #expect(persisted.contains { $0.text == "Reviewed layout" && $0.senderID == peer.id }) }
        try await session.close()
    }

    @Test(arguments: ["stop", "members"])
    func delegatedReminderCannotPublishAfterGroupAuthorityChanges(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-delegated-reminder-stop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let sender = try await agents.create(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let peer = try await agents.create(name: "Designer", providerID: "group-reply-fixture", modelID: "test")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [sender.id, peer.id])
        let audience = try await groups.audience(groupID: group.id, senderID: sender.id)
        let incoming = RoomMessage(groupID: group.id, senderID: sender.id, text: "Review this")
        try await groups.postAgentMessage(incoming, audience: audience, lifetime: .init())
        _ = try #require(await groups.messages(groupID: group.id).first { $0.id == incoming.id })
        let registry = ProviderRegistry(), gate = GroupReplyReminderGate(), originID = UUID()
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog())
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "mailbox.json"))
        let session = AgentMessagingSession(originConversationID: originID, agents: agents, messenger: messenger,
            registry: registry, coordinator: coordinator, groups: groups)
        await registry.register(GroupReplyAppProvider { request, execute in
            if request.messages.contains(where: { $0.text.contains("host-bound group delegation reminder") }) {
                await gate.wait()
                do {
                    let call = try NormalizedToolCall(id: "late-reminder", name: "SendMessage",
                        argumentsJSON: Data(#"{"text":"LATE_DELEGATED_REPLY"}"#.utf8))
                    _ = try await execute(call)
                } catch {}
            }
            return "PRIVATE_DELEGATED_DRAFT"
        })
        let task = Task { try await groups.run(groupID: group.id,
            responder: GroupConversationResponder(groupID: group.id, registry: registry, coordinator: coordinator,
                messaging: session, delegatedMessage: incoming, toolScopeID: originID),
            delegatedAudience: audience, delegatedSenderID: sender.id) }
        defer { task.cancel(); Task { await gate.open() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        if mode == "stop" { await groups.stop(groupID: group.id) }
        else { try await groups.updateMembers(groupID: group.id, memberIDs: [sender.id]) }
        await gate.open()
        _ = try? await task.value
        let persisted = await groups.messages(groupID: group.id)
        #expect(!persisted.contains { $0.text.contains("PRIVATE_DELEGATED_DRAFT") || $0.text.contains("LATE_DELEGATED_REPLY") })
        try await session.close()
    }

    @Test func backgroundPeerReplyQuotesOnlyDestinationRoomWithDurableReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-background-group-reply-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let sender = try await agents.create(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let peer = try await agents.create(name: "Designer", providerID: "group-reply-fixture", modelID: "test")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [sender.id, peer.id])
        let other = try await groups.create(name: "Other team", memberIDs: [sender.id, peer.id])
        let foreign = try await groups.postUserMessage("Private other-room text", groupID: other.id)
        let audience = try await groups.audience(groupID: group.id, senderID: sender.id)
        let incoming = RoomMessage(groupID: group.id, senderID: sender.id, text: "Please review the layout")
        try await groups.postAgentMessage(incoming, audience: audience, lifetime: .init())
        let savedIncoming = try #require(await groups.messages(groupID: group.id).first { $0.id == incoming.id })
        let originID = UUID()
        let registry = ProviderRegistry()
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog())
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "mailbox.json"))
        let session = AgentMessagingSession(originConversationID: originID, agents: agents, messenger: messenger,
            registry: registry, coordinator: coordinator, groups: groups)
        let probe = GroupReplyAppProbe()
        await registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            #expect(request.messages.contains { $0.role == .system && $0.text.contains("Reply directory:")
                && $0.text.contains(savedIncoming.id.uuidString) && !$0.text.contains(foreign.id.uuidString) })
            #expect(request.attachmentsByMessageID.isEmpty)
            let badQuote = try NormalizedToolCall(id: "foreign", name: "SendMessage",
                argumentsJSON: JSONEncoder().encode(["text": "Wrong room", "reply_to": foreign.id.uuidString]))
            #expect(try await execute(badQuote).isError)
            let badImage = try NormalizedToolCall(id: "image", name: "SendMessage",
                argumentsJSON: Data(#"{"text":"No borrowed images","images":["old"]}"#.utf8))
            do { #expect(try await execute(badImage).isError) }
            catch { #expect(String(describing: error).contains("schemaMismatch")) }
            let target = try #require(savedIncoming.shortAddress)
            let reply = try NormalizedToolCall(id: "quoted", name: "SendMessage",
                argumentsJSON: JSONEncoder().encode(["text": "Increase button contrast", "reply_to": target]))
            await probe.record(try GroupReplySavedReceipt.decode(try await execute(reply)))
            return "Do not duplicate"
        })
        let produced = try await groups.run(groupID: group.id,
            responder: GroupConversationResponder(groupID: group.id, registry: registry, coordinator: coordinator,
                messaging: session, delegatedMessage: savedIncoming, toolScopeID: originID),
            delegatedAudience: audience, delegatedSenderID: sender.id)
        expectNoDifference(produced.map(\.text), ["Increase button contrast"])
        let reply = try #require(produced.first)
        expectNoDifference(reply.replyToMessageID, savedIncoming.id)
        expectNoDifference(reply.senderID, peer.id)
        let receipts = await probe.receipts
        expectNoDifference(receipts.first?.messageID, reply.id)
        expectNoDifference(receipts.first?.shortAddress, reply.shortAddress)
        let restored = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let persisted = await restored.messages(groupID: group.id)
        expectNoDifference(persisted.first { $0.id == reply.id }?.replyToMessageID, savedIncoming.id)
        let projection = GroupThreadProjection(history: persisted, groupID: group.id)
        expectNoDifference(projection.root(containing: reply.id), savedIncoming.id)
        try await session.close()
    }

    @Test func backgroundChoicePausesAndOnlyItsAskerResumesAfterHumanAnswer() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-background-choice-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let sender = try await agents.create(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let asker = try await agents.create(name: "Designer", providerID: "group-reply-fixture", modelID: "test")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Team", memberIDs: [sender.id, asker.id])
        let audience = try await groups.audience(groupID: group.id, senderID: sender.id)
        let incoming = RoomMessage(groupID: group.id, senderID: sender.id, text: "Ask the user which layout to use")
        try await groups.postAgentMessage(incoming, audience: audience, lifetime: .init())
        let registry = ProviderRegistry(), probe = GroupReplyAppProbe()
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog())
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "mailbox.json"))
        let originID = UUID()
        let session = AgentMessagingSession(originConversationID: originID, agents: agents, messenger: messenger,
            registry: registry, coordinator: coordinator, groups: groups)
        await registry.register(GroupReplyAppProvider { request, execute in
            let step = await probe.record(request)
            #expect(request.messages.first?.text.contains(asker.id.uuidString) == true)
            if step == 1 {
                #expect(request.messages.contains { $0.text.contains("peer-message wake") })
                #expect(request.messages.contains { $0.role == .system
                    && $0.text.contains("This ends the current turn until a human responds in a new host-controlled turn")
                    && $0.text.contains("Widgets are available only where this host tool explicitly advertises them")
                    && !$0.text.contains("No background/mailbox widgets are supported") })
                let call = try NormalizedToolCall(id: "background-choice", name: "SendMessage",
                    argumentsJSON: Data(#"{"type":"widget","reply_to":"\#(incoming.id.uuidString)","widget":{"prompt":"Which layout?","options":[{"label":"Grid","value":"Use a grid"},{"label":"List","value":"Use a list"}]}}"#.utf8))
                do { _ = try await execute(call); Issue.record("A saved choice must pause the peer wake") }
                catch let suspension as ToolTurnSuspension {
                    await probe.record(try GroupReplySavedReceipt.decode(suspension.result))
                    throw suspension
                }
                return "Must not duplicate"
            }
            expectNoDifference(step, 2)
            #expect(request.messages.contains { $0.role == .system && $0.text.contains("answers or dismisses your saved question") })
            return try await publishReplyFixture("Use the selected grid layout", using: execute)
        })
        let first = try await groups.run(groupID: group.id,
            responder: GroupConversationResponder(groupID: group.id, registry: registry, coordinator: coordinator,
                messaging: session, delegatedMessage: incoming, toolScopeID: originID),
            delegatedAudience: audience, delegatedSenderID: sender.id)
        let question = try #require(first.first { $0.question != nil })
        expectNoDifference(question.senderID, asker.id)
        expectNoDifference(question.replyToMessageID, incoming.id)
        #expect(question.question?.isPending == true)
        let receipts = await probe.receipts
        expectNoDifference(receipts.first?.messageID, question.id)
        try await session.close()
        let restored = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        do {
            _ = try await restored.answerQuestion(groupID: group.id, messageID: question.id,
                answer: .option(0), accountID: "other", lifetime: .init())
            Issue.record("Another account must not answer a saved question")
        } catch is AgentQuestionError {}
        let answer = try await restored.answerQuestion(groupID: group.id, messageID: question.id,
            answer: .option(0), accountID: "local", lifetime: .init())
        expectNoDifference(answer.questionReplyTo, question.id)
        expectNoDifference(answer.replyToMessageID, question.id)
        let continued = try await restored.run(groupID: group.id,
            responder: GroupConversationResponder(groupID: group.id, registry: registry, coordinator: coordinator,
                questionAccountID: "local", questionLifetime: .init()))
        expectNoDifference(continued.map(\.senderID), [asker.id])
        expectNoDifference(continued.map(\.text), ["Use the selected grid layout"])
        let persisted = await restored.messages(groupID: group.id)
        #expect(persisted.first { $0.id == question.id }?.question?.isPending == false)
    }

    @Test(arguments: [false, true]) func backgroundReplyRevokedBeforePublication(widget: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-background-revoke-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Designer", providerID: "group-reply-fixture", modelID: "test")
        let registry = ProviderRegistry()
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "mailbox.json"))
        let originID = UUID(), groupID = UUID()
        let session = AgentMessagingSession(originConversationID: originID, agents: agents, messenger: messenger,
            registry: registry, coordinator: TurnCoordinator(registry: registry))
        let target = RoomMessage(groupID: groupID, senderID: UUID(), text: "Earlier peer task")
        let publisher = try await session.savedBackgroundGroupPublisher(for: agent.id, groupID: groupID, memberIDs: [agent.id],
            replyHistory: [target]) { _ in Issue.record("Revoked turn must not publish"); return nil }
        try await session.close()
        let payload = widget
            ? Data(#"{"type":"widget","widget":{"prompt":"Late choice","options":[{"label":"Proceed"}]}}"#.utf8)
            : try JSONEncoder().encode(["text": "Late", "reply_to": target.id.uuidString])
        let call = try NormalizedToolCall(id: "late", name: "SendMessage", argumentsJSON: payload)
        #expect(try await publisher.execute(call, context: .init(conversationID: originID)).isError)
    }

    @Test(arguments: [false, true])
    func delegatedRoomWakeDoesNotGainReplyRouting(quotedQuestion: Bool) async throws {
        let groupID = UUID()
        let agent = AgentProfile(name: "Engineer", providerID: "group-reply-fixture", modelID: "test")
        let source = RoomMessage(groupID: groupID, senderID: nil, text: "User request")
        let incoming = RoomMessage(groupID: groupID, senderID: UUID(), text: "Peer task")
        let group = AgentGroup(id: groupID, name: "Team", memberIDs: [agent.id])
        let registry = ProviderRegistry()
        await registry.register(GroupReplyAppProvider { request, execute in
            #expect(!request.messages.contains { $0.text.contains("Reply directory:") })
            #expect(!request.messages.contains { $0.text.contains("[descriptive label](sand-msg:<shortAddress>)") })
            let payload: [String: Any] = quotedQuestion
                ? ["type": "widget", "widget": ["prompt": "Not authorized", "options": [["label": "Continue"]]], "reply_to": source.id.uuidString]
                : ["text": "Not authorized", "reply_to": source.id.uuidString]
            let call = try NormalizedToolCall(id: "foreign-route", name: "SendMessage", argumentsJSON: JSONSerialization.data(withJSONObject: payload))
            do { #expect(try await execute(call).isError) } catch {}
            return "PASS"
        })
        let responder = GroupConversationResponder(groupID: groupID, registry: registry,
            coordinator: TurnCoordinator(registry: registry, toolCatalog: ToolCatalog()),
            delegatedMessage: incoming, questionAccountID: "local", questionLifetime: .init())
        _ = try await responder.respond(agent: agent, history: [source, incoming],
            context: GroupTurnContext(group: group, members: [.init(agent)], respondingMemberIDs: [agent.id], round: 0, newMessageIDs: [incoming.id]),
            onTools: { _ in }, onPublication: { _ in Issue.record("Unsupported context must not publish a reply") })
    }

    private func quotedQuestionFixture(withImage: Bool = false) async throws -> (URL, AppModel, AgentGroup, RoomMessage, RoomMessage, GroupReplyAppProbe) {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-question-reply-app-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "group-reply-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Review team", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        let initial = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            guard await initial.record(request) == 1 else { return "PASS" }
            return try await publishReplyFixture("Design proposal to discuss", using: execute)
        })
        await model.sendGroupMessage(groupID: group.id, text: "@Designer propose a design")
        let original = try #require(model.groupMessages[group.id]?.first { $0.senderID == designer.id && $0.text == "Design proposal to discuss" })
        let target = withImage ? try #require(original.shortAddress) : original.id.uuidString
        var images: [AttachmentMetadata] = []
        if withImage {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<8 { for x in 0..<8 { bitmap.setColor(.blue, atX: x, y: y) } }
            let file = root.appending(path: "review.png")
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
            images = try await model.importAgentMessageImages([file])
        }
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            #expect(request.messages.first?.text.contains(engineer.id.uuidString) == true)
            #expect(request.messages.contains { $0.text.contains("Reply directory:") && $0.text.contains(original.id.uuidString) })
            expectNoDifference(request.attachmentsByMessageID.isEmpty, !withImage)
            let payload: [String: Any] = ["type": "widget", "reply_to": target, "widget": [
                "prompt": "Which part of this proposal should we review?", "allowCustom": true, "dismissOnMoveOn": true,
                "options": [["label": "Layout", "value": "@everyone review layout"], ["label": "Typography", "value": "@Designer review typography"]]
            ]]
            _ = try await execute(.init(id: "quoted-question", name: "SendMessage", argumentsJSON: JSONSerialization.data(withJSONObject: payload)))
            Issue.record("Saved question must suspend the turn")
            return "Must never publish"
        })
        await model.sendGroupMessage(groupID: group.id, text: "@Engineer ask about the proposal", images: images)
        #expect(model.runningGroups.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        #expect(model.errorMessage == nil)
        let question = try #require(model.groupMessages[group.id]?.first { $0.question != nil })
        expectNoDifference(question.replyToMessageID, original.id)
        expectNoDifference(question.shortAddress, "t1s0")
        expectNoDifference(question.senderID, engineer.id)
        #expect(question.images == nil && question.questionReplyTo == nil && model.canAnswerGroupQuestion(question))
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        return (root, model, group, original, question, probe)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("@Designer review everything"), .dismissed], [false, true])
    func quotedChoiceSurvivesRestartAndAnswerOnlyResumesAsker(answer: AgentQuestionAnswer, withImage: Bool) async throws {
        let (root, _, group, original, question, _) = try await quotedQuestionFixture(withImage: withImage)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        let pending = try #require(restored.groupMessages[group.id]?.first { $0.id == question.id })
        expectNoDifference(pending, try persistedMessage(question))
        let savedOriginal = try #require(restored.groupMessages[group.id]?.first { $0.id == original.id })
        expectNoDifference(savedOriginal, try persistedMessage(original))
        #expect(restored.canAnswerGroupQuestion(pending))
        let askerID = try #require(question.senderID)
        let probe = GroupReplyAppProbe()
        await restored.registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            #expect(request.messages.first?.text.contains(askerID.uuidString) == true)
            #expect(request.messages.contains { $0.role == .system && $0.text.contains("not a tool approval") })
            #expect(request.attachmentsByMessageID.isEmpty)
            return try await publishReplyFixture("Decision noted.", using: execute)
        })
        let permission = await restored.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        await restored.groupQuestionAnswered(pending, answer: answer)
        await restored.groupQuestionAnswered(pending, answer: answer)
        let messages = restored.groupMessages[group.id, default: []]
        let updated = try #require(messages.first { $0.id == question.id })
        expectNoDifference(updated.replyToMessageID, original.id)
        expectNoDifference(updated.question?.answer, answer)
        expectNoDifference(messages.first { $0.id == original.id }, savedOriginal)
        let answers = messages.filter { $0.questionReplyTo == question.id }
        expectNoDifference(answers.count, 1)
        expectNoDifference(answers.first?.shortAddress, "t2u")
        expectNoDifference(answers.first?.replyToMessageID, question.id)
        expectNoDifference(messages.first { $0.text == "Decision noted." }?.replyToMessageID, answers.first?.id)
        let threads = GroupThreadProjection(history: messages, groupID: group.id)
        expectNoDifference(threads.root(containing: try #require(answers.first).id), original.id)
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
        let after = await restored.localToolPermissionPolicy.effectivePermission(for: .writeFile)
        expectNoDifference(after, permission)
        #expect(restored.runningGroups.isEmpty && restored.pendingAutoReviewApprovals.isEmpty && restored.errorMessage == nil)
    }

    @Test(arguments: [AgentQuestionAnswer.option(0), .custom("@Designer review everything"), .dismissed], [false, true])
    func answeredQuestionDraftCanOnlyBePublishedByItsAsker(answer: AgentQuestionAnswer, withImage: Bool) async throws {
        let (root, _, group, original, question, _) = try await quotedQuestionFixture(withImage: withImage)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        let pending = try #require(model.groupMessages[group.id]?.first { $0.id == question.id })
        let asker = try #require(question.senderID)
        let probe = GroupReplyAppProbe()
        await model.registry.register(GroupReplyAppProvider { request, execute in
            _ = await probe.record(request)
            #expect(request.messages.first?.text.contains(asker.uuidString) == true)
            #expect(request.attachmentsByMessageID.isEmpty)
            if request.messages.contains(where: { $0.text.contains("host-bound reminder for the same group turn") }) {
                expectNoDifference(request.tools.map(\.name), ["SendMessage"])
                #expect(request.toolExchanges.contains { $0.assistantText == "PRIVATE QUESTION DRAFT" })
                return try await publishReplyFixture("Decision after answer.", using: execute)
            }
            return "PRIVATE QUESTION DRAFT"
        })
        await model.groupQuestionAnswered(pending, answer: answer)
        let messages = model.groupMessages[group.id, default: []]
        let updated = try #require(messages.first { $0.id == question.id })
        expectNoDifference(updated.question?.answer, answer)
        let answerMessage = try #require(messages.first { $0.questionReplyTo == question.id })
        let replies = messages.filter { $0.text == "Decision after answer." }
        let requests = await probe.requests
        if answer == .dismissed {
            #expect(requests.count == 1 && replies.isEmpty)
        } else {
            #expect(requests.count == 2 && replies.count == 1)
            #expect(replies.first?.senderID == asker)
            #expect(replies.first?.replyToMessageID == answerMessage.id)
        }
        #expect(!messages.contains { $0.text.contains("PRIVATE QUESTION DRAFT") || $0.text.contains("host-bound reminder") })
        expectNoDifference(messages.first { $0.id == original.id }, try persistedMessage(original))
        #expect(model.pendingAutoReviewApprovals.isEmpty && model.runningGroups.isEmpty && model.errorMessage == nil)
    }

    private func persistedMessage(_ message: RoomMessage) throws -> RoomMessage {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(RoomMessage.self, from: encoder.encode(message))
    }

    @Test(arguments: ["account", "members", "archive", "move-on"])
    func staleQuotedQuestionCannotResumeOrAlterOriginal(mode: String) async throws {
        let (root, model, group, original, question, probe) = try await quotedQuestionFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        if mode == "account" { model.settings.accountScope = "other" }
        if mode == "members" {
            await model.updateGroupMembers(groupID: group.id, memberIDs: [group.memberIDs[1]])
            await model.updateGroupMembers(groupID: group.id, memberIDs: group.memberIDs)
        }
        if mode == "archive" { await model.archiveAgent(id: group.memberIDs[0]) }
        if mode == "move-on" {
            await model.registry.register(GroupReplyAppProvider { _, _ in "PASS" })
            await model.sendGroupMessage(groupID: group.id, text: "@Engineer move on")
        }
        #expect(!model.canAnswerGroupQuestion(question))
        await model.groupQuestionAnswered(question, answer: .option(0))
        let messages = model.groupMessages[group.id, default: []]
        #expect(messages.allSatisfy { $0.questionReplyTo == nil })
        expectNoDifference(messages.first { $0.id == original.id }, original)
        expectNoDifference(messages.first { $0.id == question.id }?.replyToMessageID, original.id)
        let requests = await probe.requests
        expectNoDifference(requests.count, 1)
    }

    @Test(.serialized, arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func quotedChoiceCardsRenderInSevenLanguagesAndBothAppearances(language: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-question-reply-render-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let groupID = UUID()
        let agent = AgentProfile(name: "Engineer", providerID: "fixture", modelID: "test")
        let original = RoomMessage(groupID: groupID, senderID: UUID(), text: "Design proposal: prioritize readable typography and a clear layout. " + String(repeating: "Additional design context. ", count: 20))
        let question = try AgentQuestion.parse(Data(#"{"prompt":"Which part should we review?","options":[{"label":"Layout","value":"@everyone review layout"},{"label":"Typography","value":"@Designer review typography"}],"allowCustom":true}"#.utf8))
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for state in ["pending", "answered", "missing", "retired"] {
            var message = RoomMessage(groupID: groupID, senderID: agent.id, text: question.prompt)
            message.replyToMessageID = original.id
            var card = GroupQuestion(question: question, accountID: "local", memberIDs: [agent.id])
            if state == "answered" { card.answer = .option(0) }
            if state == "retired" { card.retired = true }
            message.question = card
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: GroupMessageBubble(message: message, agent: agent,
                        questionEnabled: card.isPending, onQuestionAnswer: { _ in },
                        replySource: state == "missing" ? nil : original, replyAuthor: "Designer", onShowReply: { _ in }, onReaction: {})
                        .padding(16).frame(width: 380).background(FiliconTheme.canvas)
                        .environmentObject(model).environment(\.locale, Locale(identifier: language))
                        .environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let size = host.fittingSize
                    expectNoDifference(size.width, 380)
                    #expect(size.height > (state == "retired" ? 180 : 250) && size.height < 880)
                    host.frame = .init(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "question-reply-\(language)-\(state)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
    }
}
