import AppKit
import Foundation
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private final class ReplyRecoveryFault: @unchecked Sendable {
    private let lock = NSLock()
    private let release = DispatchSemaphore(value: 0)
    private var action: Bool?
    private var expiredValue = false
    var expired: Bool { lock.withLock { expiredValue } }
    private var waiting = false
    private var hits = 0
    var isWaiting: Bool { lock.withLock { waiting } }
    var count: Int { lock.withLock { hits } }
    func arm(hold: Bool = false) { lock.withLock { action = hold } }
    func open() { release.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let next = lock.withLock { () -> Bool? in
            guard point == .afterReservationPersist, let next = action else { return nil }
            action = nil; hits += 1; waiting = next; return next
        }
        guard let next else { return }
        if !next { throw CocoaError(.fileWriteUnknown) }
        if release.wait(timeout: .now() + 10) == .timedOut {
            lock.withLock { expiredValue = true }; throw CocoaError(.fileWriteUnknown)
        }
    }
}

private actor ReplyRecoveryProbe {
    private(set) var requests = 0
    func record() { requests += 1 }
}

private struct ReplyRecoveryProvider: InteractiveToolProvider {
    let mode: String
    let images: [String]
    let fault: ReplyRecoveryFault
    let probe: ReplyRecoveryProbe
    var descriptor: ProviderDescriptor {
        .init(id: "reply-recovery", displayName: "Reply recovery fixture", requiresAPIKey: false, supportsToolCalling: mode != "final")
    }
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .image]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> { response(execute: nil) }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        response(execute: executeTool)
    }
    private func response(execute: (@Sendable (NormalizedToolCall) async throws -> NormalizedToolResult)?) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    await probe.record()
                    if mode != "image" { fault.arm() }
                    if mode != "final" {
                        let tool = try #require(execute)
                        var body: [String: Any] = ["text": "Saved response"]
                        if !images.isEmpty { body["images"] = images }
                        let result = try await tool(.init(id: "saved-reply", name: "SendMessage", argumentsJSON: JSONSerialization.data(withJSONObject: body)))
                        #expect(!result.isError)
                    }
                    continuation.yield(.textDelta(mode == "final" ? "Saved response" : "Private final draft"))
                    continuation.yield(.completed(.stop)); continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Restore saved manual replies", .serialized, .timeLimit(.minutes(1)))
struct ManualReplyRecoveryAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let message: AgentMessage
        let publication: RoomMessage
        let chat: Conversation
        let fault: ReplyRecoveryFault
        let probe: ReplyRecoveryProbe
        let imageBytes: Data?
    }
    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(predicate())
    }
    private func fixture(mode: String = "final") async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "manual-reply-recovery-\(UUID())")
        let fault = ReplyRecoveryFault(), probe = ReplyRecoveryProbe()
        let initial = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { try fault.inject($0) })
        await initial.bootstrap()
        var images: [AttachmentMetadata] = [], imageBytes: Data?
        if mode == "image" {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            for y in 0..<8 { for x in 0..<8 { bitmap.setColor(NSColor(deviceRed: 0.2, green: 0.4, blue: 0.8, alpha: 1), atX: x, y: y) } }
            let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
            let file = root.appending(path: "review.png"); try bytes.write(to: file)
            images = try await initial.importAgentMessageImages([file]); imageBytes = bytes
        }
        await initial.registry.register(ReplyRecoveryProvider(mode: mode, images: images.map(\.id), fault: fault, probe: probe))
        let sender = try #require(await initial.createAgent(name: "Sender", summary: "", instructions: "SENDER PRIVATE", providerID: "reply-recovery", modelID: "test"))
        let recipient = try #require(await initial.createAgent(name: "Recipient", summary: "", instructions: "RECIPIENT PRIVATE", providerID: "reply-recovery", modelID: "test"))
        #expect(await initial.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Review this work", images: images))
        if mode == "image" {
            try await waitUntil { !initial.pendingAutoReviewApprovals.isEmpty }
            let approval = try #require(initial.pendingAutoReviewApprovals.first)
            let scope = try #require(initial.runningAgentMessageScopes.first)
            fault.arm()
            await initial.resolveGroupApproval(approval, groupID: scope, approve: true)
        }
        try await waitUntil { initial.runningAgentMessageScopes.isEmpty }
        await initial.reloadAgentMessages()
        let message = try #require(initial.agentMessages.first)
        let publication = try #require(message.delivery?.publications?.first ?? message.delivery?.finalPublication)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let owner = try #require(try await store.uniqueBoundConversation(accountID: "local", agentID: recipient.id))
        let chat = try #require(try await store.conversation(id: owner.id))
        #expect(!chat.messages.contains { $0.id == publication.id })
        expectNoDifference(fault.count, 1)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: { try fault.inject($0) })
        await model.bootstrap()
        // Opening Messages reloads the post-onboarding account snapshot.
        await model.reloadAgentMessages()
        let restoredMessage = try #require(model.agentMessages.first { $0.id == message.id })
        let restoredPublication = try #require(restoredMessage.delivery?.publications?.first ?? restoredMessage.delivery?.finalPublication)
        return .init(root: root, model: model, message: restoredMessage, publication: restoredPublication, chat: chat, fault: fault, probe: probe, imageBytes: imageBytes)
    }

    @Test(arguments: ["explicit", "final", "image"])
    func restartRestoresTheCommittedReplyOnceWithoutExecutingAnyWork(mode: String) async throws {
        let f = try await fixture(mode: mode); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = ["agent-messages.json", "agent-conversations.json", "agents.json"].map { f.root.appending(path: $0) }
        let before = try files.map { try Data(contentsOf: $0) }
        let eligible = f.model.canRecoverAgentMessage(f.message)
        try #require(eligible)
        let success = await f.model.recoverAgentMessage(id: f.message.id)
        try #require(success, "\(f.model.errorMessage ?? "No recovery error")")
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        let chat = try #require(try await store.conversation(id: f.chat.id))
        let projected = try #require(chat.messages.first { $0.id == f.publication.id })
        let source = try AgentMessageSource(accountID: "local", originConversationID: f.message.delivery!.originConversationID,
            deliveryID: f.message.id, senderAgentID: f.message.senderID, recipientAgentID: f.message.recipientID, kind: .publication)
        expectNoDifference(projected.agentMessageSource, source)
        expectNoDifference(projected.text, f.publication.text)
        expectNoDifference(projected.attachments, f.publication.images ?? [])
        expectNoDifference(chat.messages.filter { $0.id != projected.id }, f.chat.messages)
        #expect(!chat.messages.contains { $0.text.contains("Private final draft") })
        let first = f.model.conversations
        #expect(await f.model.recoverAgentMessage(id: f.message.id))
        expectNoDifference(f.model.conversations, first)
        expectNoDifference(try files.map { try Data(contentsOf: $0) }, before)
        let requests = await f.probe.requests
        expectNoDifference(requests, 1)
        #expect(f.model.runningAgentMessageScopes.isEmpty && f.model.pendingAutoReviewApprovals.isEmpty)
        if let image = projected.attachments.first, let bytes = f.imageBytes {
            let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
            let restored = try await lifecycle.data(for: image, owner: .init(conversationID: chat.id, messageID: projected.id))
            expectNoDifference(restored, bytes)
        }
    }

    @Test(arguments: ["account", "archived", "hidden", "sidebar-hidden", "deleted", "ambiguous", "retired", "missing-context", "corrupt-image"])
    func restorationRequiresTheOriginalAccountAndExistingAvailableRecipientChat(mode: String) async throws {
        let f = try await fixture(mode: mode == "corrupt-image" ? "image" : "final")
        defer { try? FileManager.default.removeItem(at: f.root) }
        var model = f.model
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        if mode == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other"); model.settings.accountScope = "other" }
        if mode == "archived" { await model.archiveAgent(id: f.message.recipientID) }
        if mode == "hidden" { var chat = f.chat; chat.hiddenAt = Date(); try await store.upsert(chat, replacingLoadedMessageIDs: [], historyComplete: true) }
        if mode == "sidebar-hidden" { #expect(await model.saveBoundConversationVisibility(id: f.chat.id, hidden: true)) }
        if mode == "deleted" { try await store.delete(id: f.chat.id) }
        if mode == "ambiguous" {
            var other = Conversation(title: "Other"); other.agentBinding = f.chat.agentBinding
            try await store.upsert(other, replacingLoadedMessageIDs: [], historyComplete: true)
        }
        if mode == "retired" {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            try await contexts.retireProjection(conversationID: f.chat.id)
            // Reopening reloads the durable retirement instead of borrowing another actor's cache.
            model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
            await model.bootstrap()
            await model.reloadAgentMessages()
        }
        if mode == "missing-context" {
            try Data(#"{"records":[],"mailboxes":[]}"#.utf8).write(to: f.root.appending(path: "agent-conversations.json"))
            model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
            await model.bootstrap()
            await model.reloadAgentMessages()
        }
        if mode == "corrupt-image" {
            let image = try #require(f.publication.images?.first)
            try Data(repeating: 0, count: Int(image.byteCount)).write(to: f.root.appending(path: "agent-message-images/\(image.id.prefix(2))/\(image.id)"))
        }
        let before = try await store.load(), mailbox = try Data(contentsOf: f.root.appending(path: "agent-messages.json"))
        #expect(!(await model.recoverAgentMessage(id: f.message.id)))
        let after = try await store.load(), requests = await f.probe.requests
        expectNoDifference(after, before); expectNoDifference(requests, 1)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "agent-messages.json")), mailbox)
    }

    @Test(arguments: ["stop", "account", "binding-aba", "hidden-aba", "persona-aba"])
    func finalStorageHopRejectsARevokedRecoveryAndAllowsAFreshRetry(mode: String) async throws {
        let f = try await fixture(); defer { f.fault.open(); try? FileManager.default.removeItem(at: f.root) }
        f.fault.arm(hold: true)
        let task = Task { await f.model.recoverAgentMessage(id: f.message.id) }
        try await waitUntil { f.fault.isWaiting }
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        if mode == "stop" { f.model.selection = f.chat.id; f.model.cancel() }
        if mode == "account" { await f.model.cancelAutoReviewApprovals(nextAccountID: "other") }
        if mode == "binding-aba" {
            let index = try #require(f.model.conversations.firstIndex { $0.id == f.chat.id })
            let original = f.model.conversations[index].agentBinding
            f.model.conversations[index].agentBinding = .init(accountID: "local", agentID: f.message.senderID)
            f.model.conversations[index].agentBinding = original
        }
        if mode == "hidden-aba" {
            let index = try #require(f.model.conversations.firstIndex { $0.id == f.chat.id })
            f.model.conversations[index].hiddenAt = Date(timeIntervalSince1970: 4_000)
            f.model.conversations[index].hiddenAt = f.chat.hiddenAt
        }
        if mode == "persona-aba" { await f.model.archiveAgent(id: f.message.recipientID); await f.model.restoreAgent(id: f.message.recipientID) }
        f.fault.open()
        #expect(!(await task.value)); #expect(!f.fault.expired)
        let unchanged = try #require(try await store.conversation(id: f.chat.id))
        expectNoDifference(unchanged, f.chat)
        if mode == "account" { await f.model.cancelAutoReviewApprovals(nextAccountID: "local") }
        await f.model.reloadAgentMessages()
        #expect(await f.model.recoverAgentMessage(id: f.message.id))
        let restored = try #require(try await store.conversation(id: f.chat.id))
        expectNoDifference(restored.messages.filter { $0.id == f.publication.id }.count, 1)
        let requests = await f.probe.requests
        expectNoDifference(requests, 1)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func savedReplyActionRendersInSevenLanguages(language: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 12) {
                    AgentSavedRepliesAction(messageID: UUID(), busy: false, disabled: false, restore: {})
                    Text(FiliconLocalization.string("Saved replies are available in the recipient's chat."))
                }.padding(20).frame(width: 400).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 400, height: 160); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 160)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appending(path: "saved-replies-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
