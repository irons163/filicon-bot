import Foundation
import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor DirectBranchProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}
private struct DirectBranchProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "fake", displayName: "Branch fixture", requiresAPIKey: false)
    let probe: DirectBranchProbe
    func models() async throws -> [AIModel] { [.init(id: "fake-stream")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.textDelta("BRANCH_REPLY")); continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Independent direct text branches", .serialized, .timeLimit(.minutes(1)))
struct DirectTextBranchAppTests {
    private func fixture() async throws -> (URL, AppModel, Conversation) {
        let root = FileManager.default.temporaryDirectory.appending(path: "direct-text-branch-\(UUID())")
        let first = ChatMessage(role: .user, text: "First question")
        let answer = ChatMessage(role: .assistant, text: "First answer")
        let skipped = ChatMessage(role: .assistant, text: "PRIVATE TOOL RESULT", toolActivities: [
            .init(id: "tool", name: "fixture", argumentsJSON: "{}", status: .succeeded)])
        let reference = ChatMessage(role: .assistant, text: "[Earlier message](sand-msg:t0u)")
        let anchor = ChatMessage(role: .user, text: "Follow-up")
        let later = ChatMessage(role: .assistant, text: "AFTER THE BRANCH")
        let chat = Conversation(title: "Original", providerID: "fake", modelID: "fake-stream", messages: [first, answer, skipped, reference, anchor, later])
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([chat])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        try await model.loadAllMessages(for: chat.id)
        let loaded = try #require(model.conversations.first { $0.id == chat.id })
        return (root, model, loaded)
    }

    @Test func reviewCopiesOnlyVisiblePlainTextThroughTheSelectedMessageAndReopens() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        let original = try #require(try await ConversationStore(fileURL: root.appending(path: "conversations.json")).conversation(id: source.id))
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
        expectNoDifference(review.messages.map(\.text), ["First question", "First answer", "Follow-up"])
        expectNoDifference(review.omittedCount, 2)
        #expect(review.messages.allSatisfy { $0.attachments.isEmpty && $0.toolActivities.isEmpty && $0.transcriptCards.isEmpty && $0.shortAddress == nil })
        let id = try #require(await model.createDirectTextBranch(review, title: "New discussion"))
        #expect(await model.createDirectTextBranch(review, title: "Duplicate") == nil)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let branch = try #require(try await store.conversation(id: id))
        expectNoDifference(branch.title, "New discussion")
        expectNoDifference(branch.messages.map(\.text), review.messages.map(\.text))
        #expect(branch.agentBinding == nil && Set(branch.messages.map(\.id)).isDisjoint(with: Set(source.messages.map(\.id))))
        let unchanged = try await store.conversation(id: source.id)
        expectNoDifference(unchanged, original)
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        try await reopened.loadAllMessages(for: id)
        expectNoDifference(reopened.conversations.first { $0.id == id }?.messages.map(\.text), review.messages.map(\.text))
    }

    @Test func firstSendUsesTheReviewedTextWithoutRunningDuringCreation() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let probe = DirectBranchProbe(); await model.registry.register(DirectBranchProvider(probe: probe))
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
        let id = try #require(await model.createDirectTextBranch(review, title: "New discussion"))
        #expect(await probe.requests.isEmpty)
        model.selection = id; await model.refreshModels()
        model.draft = "New task"; model.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await probe.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let request = try #require(await probe.requests.first)
        #expect(request.conversationID == id)
        #expect(request.messages.contains { $0.text == "First question" })
        #expect(request.messages.contains { $0.text == "First answer" })
        #expect(request.messages.contains { $0.text == "Follow-up" })
        #expect(request.messages.contains { $0.text == "New task" })
        #expect(!request.messages.contains { $0.text.contains("PRIVATE TOOL RESULT") || $0.text.contains("AFTER THE BRANCH") })
        while model.isConversationWorking(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.isConversationWorking(id))
    }

    @Test(arguments: ["image", "document"])
    func branchKeepsReviewedTextButDoesNotCopyOrSendItsAttachments(kind: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "direct-branch-attachment-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let attachment = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "PRIVATE_ATTACHMENT_NAME",
            mimeType: kind == "image" ? "image/png" : "text/plain", byteCount: 1,
            kind: kind == "image" ? .image : .document, createdAt: Date())
        let selected = ChatMessage(role: .user, text: "Please review this attachment", attachments: [attachment])
        let empty = ChatMessage(role: .user, text: "", attachments: [attachment])
        let chat = Conversation(title: "Original", providerID: "fake", modelID: "fake-stream", messages: [selected, empty])
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let probe = DirectBranchProbe()
        await model.bootstrap(); await model.setAutomationRuntimeActive(false); try await model.loadAllMessages(for: chat.id)
        await model.registry.register(DirectBranchProvider(probe: probe))
        #expect(!model.canReviewDirectTextBranch(conversationID: chat.id, messageID: empty.id))
        let review = try #require(await model.reviewDirectTextBranch(conversationID: chat.id, messageID: selected.id))
        let copied = try #require(review.messages.first)
        #expect(copied.text.hasPrefix(selected.text))
        #expect(copied.text.contains(l10n("Attachment omitted from this branch.")))
        #expect(copied.attachments.isEmpty)
        #expect(review.attachmentOmittedMessageIDs.contains(copied.id))
        if kind == "image" {
            for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
                let renderReview = try #require(await model.reviewDirectTextBranch(conversationID: chat.id, messageID: selected.id))
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: DirectTextBranchView(review: renderReview).environmentObject(model)
                        .environment(\.locale, Locale(identifier: language)))
                    host.frame = .init(x: 0, y: 0, width: 560, height: 800); host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 800)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    #expect(bitmap.representation(using: .png, properties: [:]) != nil)
                }
            }
        }
        let id = try #require(await model.createDirectTextBranch(review, title: "New discussion"))
        let reopenedStore = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let branch = try #require(try await reopenedStore.conversation(id: id))
        #expect(branch.messages.allSatisfy { $0.attachments.isEmpty })
        #expect(!String(reflecting: branch).contains("PRIVATE_ATTACHMENT_NAME"))
        model.selection = id; await model.refreshModels(); model.draft = "Continue"; model.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await probe.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let request = try #require(await probe.requests.first)
        #expect(request.messages.contains { $0.text == copied.text })
        #expect(request.attachmentsByMessageID.isEmpty)
        #expect(!String(reflecting: request).contains("PRIVATE_ATTACHMENT_NAME"))
        while model.isConversationWorking(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func closedOrWrongAccountReviewCannotCreateAChat() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        let closed = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
        closed.close(); #expect(await model.createDirectTextBranch(closed, title: "Cancelled") == nil)
        let account = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
        await model.cancelAutoReviewApprovals(nextAccountID: "other")
        model.settings.accountScope = "other"
        #expect(await model.createDirectTextBranch(account, title: "Wrong account") == nil)
        let all = try await ConversationStore(fileURL: root.appending(path: "conversations.json")).load()
        expectNoDifference(all.map(\.id), [source.id])
    }

    @Test func branchRejectsBoundChatsAndNonPlainMessages() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let tool = try #require(source.messages.first { $0.text == "PRIVATE TOOL RESULT" })
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: tool.id))
        let reference = try #require(source.messages.first { $0.text.contains("sand-msg:") })
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: reference.id))
        let index = try #require(model.conversations.firstIndex { $0.id == source.id })
        model.conversations[index].agentBinding = .init(accountID: "local", agentID: UUID())
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
    }

    @Test func snapshotIsBoundedAndDoesNotTrimSelectedText() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "direct-branch-limit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let messages = (0..<45).map { ChatMessage(role: .user, text: "TEXT_\($0)") }
        let chat = Conversation(title: "Long", messages: messages)
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([chat])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false); try await model.loadAllMessages(for: chat.id)
        let review = try #require(await model.reviewDirectTextBranch(conversationID: chat.id, messageID: messages[44].id))
        expectNoDifference(review.messages.map(\.text), (5..<45).map { "TEXT_\($0)" })
        expectNoDifference(review.omittedCount, 5)
        #expect(try JSONEncoder().encode(review.messages).count <= 64_000)
        review.close()
    }

    @Test func previewRendersInSevenLanguages() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id))
        defer { review.close() }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: DirectTextBranchView(review: review).environmentObject(model)
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 560, height: 800); host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 800)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    #expect(bitmap.representation(using: .png, properties: [:]) != nil)
                }
            }
        }
    }

}
