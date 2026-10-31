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

private final class BoundBranchReservationGate: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var armed = false
    private var waiting = false
    var isWaiting: Bool { lock.withLock { waiting } }
    func arm() { lock.withLock { armed = true } }
    func release() { signal.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let shouldWait = lock.withLock {
            guard armed, point == .afterReservationPersist else { return false }
            armed = false; waiting = true; return true
        }
        guard shouldWait else { return }
        if signal.wait(timeout: .now() + 10) == .timedOut { throw CocoaError(.fileWriteUnknown) }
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

    private func boundFixture(quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> (URL, AppModel, Conversation) {
        let root = FileManager.default.temporaryDirectory.appending(path: "bound-direct-text-branch-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Private agent", instructions: "PRIVATE_AGENT_INSTRUCTIONS")
        let question = ChatMessage(role: .user, text: "Private question")
        let tool = ChatMessage(role: .assistant, text: "PRIVATE_TOOL_CONTENT", toolActivities: [
            .init(id: "tool", name: "fixture", argumentsJSON: "{}", status: .succeeded)])
        let answer = ChatMessage(role: .assistant, text: "Private answer")
        var source = Conversation(title: "Private chat", providerID: "fake", modelID: "fake-stream", messages: [question, tool, answer])
        source.agentBinding = .init(accountID: "local", agentID: agent.id)
        try await ConversationStore(fileURL: root.appending(path: "conversations.json")).save([source])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: quotaFaultInjector)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false); try await model.loadAllMessages(for: source.id)
        return (root, model, source)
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

    @Test(arguments: ["binding", "hidden", "provider", "model", "reasoning", "deleted"])
    func ordinaryBranchRejectsSourceChangesFromAnotherStore(mode: String) async throws {
        let (root, model, source) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = try #require(source.messages.first { $0.text == "Follow-up" })
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: selected.id))
        let other = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        var changed = try #require(try await other.conversation(id: source.id))
        switch mode {
        case "binding": changed.agentBinding = .init(accountID: "local", agentID: UUID())
        case "hidden": changed.hiddenAt = Date()
        case "provider": changed.providerID = "other"
        case "model": changed.modelID = "other"
        case "reasoning": changed.reasoningEffort = .high
        default: break
        }
        if mode == "deleted" { try await other.delete(id: source.id) }
        else { try await other.upsert(changed, replacingLoadedMessageIDs: [], historyComplete: true) }
        let before = try await other.load()
        #expect(await model.createDirectTextBranch(review, title: "Stale branch") == nil)
        let after = try await other.load()
        expectNoDifference(after, before)
    }

    @Test func agentBoundPrivateChatCanCreateReviewedUnboundTextBranch() async throws {
        let (root, model, source) = try await boundFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let probe = DirectBranchProbe()
        await model.registry.register(DirectBranchProvider(probe: probe))
        let answer = try #require(source.messages.last)
        #expect(model.canReviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
        #expect(review.sourceHasAgent)
        expectNoDifference(review.messages.map(\.text), ["Private question", "Private answer"])
        #expect(review.omittedCount == 1)
        let id = try #require(await model.createDirectTextBranch(review, title: "Independent"))
        #expect(await probe.requests.isEmpty)
        let branch = try #require(try await store.conversation(id: id))
        #expect(branch.agentBinding == nil)
        #expect(branch.messages.allSatisfy { $0.toolActivities.isEmpty && $0.transcriptCards.isEmpty })
        model.selection = id; await model.refreshModels(); model.draft = "Continue"; model.send()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await probe.requests.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let request = try #require(await probe.requests.first)
        #expect(request.messages.contains { $0.text == "Private question" })
        #expect(request.messages.contains { $0.text == "Private answer" })
        #expect(!String(reflecting: request).contains("PRIVATE_TOOL_CONTENT"))
        #expect(!String(reflecting: request).contains("PRIVATE_AGENT_INSTRUCTIONS"))
        while model.isConversationWorking(id), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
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

    @Test func branchRejectsNonPlainMessagesAndUnpersistedBindingChanges() async throws {
        let (root, model, source) = try await fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let tool = try #require(source.messages.first { $0.text == "PRIVATE TOOL RESULT" })
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: tool.id))
        let reference = try #require(source.messages.first { $0.text.contains("sand-msg:") })
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: reference.id))
        let index = try #require(model.conversations.firstIndex { $0.id == source.id })
        model.conversations[index].agentBinding = .init(accountID: "local", agentID: UUID())
        let anchor = try #require(source.messages.first { $0.text == "Follow-up" })
        #expect(await model.reviewDirectTextBranch(conversationID: source.id, messageID: anchor.id) == nil)
    }

    @Test(arguments: ["agent", "account", "hidden", "provider", "model", "reasoning", "duplicate", "sidebar", "rename", "messages"])
    func boundBranchReviewTracksSourceIdentityAndVisibility(mode: String) async throws {
        let (root, model, source) = try await boundFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let answer = try #require(source.messages.last)
        let binding = try #require(source.agentBinding)
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
        let index = try #require(model.conversations.firstIndex { $0.id == source.id })
        switch mode {
        case "agent", "account":
            model.conversations[index].agentBinding = .init(accountID: mode == "account" ? "other" : "local",
                agentID: mode == "agent" ? UUID() : binding.agentID)
            model.conversations[index].agentBinding = binding
        case "hidden":
            model.conversations[index].hiddenAt = Date(); model.conversations[index].hiddenAt = nil
        case "provider":
            model.conversations[index].providerID = "different"; model.conversations[index].providerID = source.providerID
        case "model":
            model.conversations[index].modelID = "different"; model.conversations[index].modelID = source.modelID
        case "reasoning":
            model.conversations[index].reasoningEffort = .high; model.conversations[index].reasoningEffort = source.reasoningEffort
        case "duplicate":
            var duplicate = Conversation(title: "Other owner"); duplicate.agentBinding = binding
            model.conversations.append(duplicate); model.conversations.removeAll { $0.id == duplicate.id }
        case "sidebar":
            let hidden = AgentSidebarVisibility(accountID: binding.accountID, agentID: binding.agentID, conversationID: source.id, hidden: true)
            model.updateSidebarVisibility(.init(revision: UInt64.max - 1, agents: model.agents, subagents: [], sidebarVisibility: [hidden]))
            model.updateSidebarVisibility(.init(revision: UInt64.max, agents: model.agents, subagents: [], sidebarVisibility: []))
        case "rename": model.conversations[index].title = "Renamed"
        default: model.conversations[index].messages.append(.init(role: .user, text: "Later message"))
        }
        let shouldSucceed = mode == "rename" || mode == "messages"
        #expect(model.canCreateDirectTextBranch(review) == shouldSucceed)
        let branch = await model.createDirectTextBranch(review, title: "Independent")
        #expect((branch != nil) == shouldSucceed)
        if let branch {
            let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
            let saved = try #require(try await store.conversation(id: branch))
            expectNoDifference(saved.messages.map(\.text), ["Private question", "Private answer"])
        }
    }

    @Test func boundBranchRejectsForeignAndAmbiguousOwners() async throws {
        let (root, model, source) = try await boundFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let binding = try #require(source.agentBinding), answer = try #require(source.messages.last)
        let index = try #require(model.conversations.firstIndex { $0.id == source.id })
        model.conversations[index].agentBinding = .init(accountID: "other", agentID: binding.agentID)
        #expect(!model.canReviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
        model.conversations[index].agentBinding = binding
        var duplicate = Conversation(title: "Ambiguous owner"); duplicate.agentBinding = binding
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.upsert(duplicate, replacingLoadedMessageIDs: [], historyComplete: true)
        #expect(await model.reviewDirectTextBranch(conversationID: source.id, messageID: answer.id) == nil)
    }

    @Test func boundBranchCannotCommitAfterOwnershipChangesDuringReservation() async throws {
        let gate = BoundBranchReservationGate()
        let (root, model, source) = try await boundFixture(quotaFaultInjector: { try gate.inject($0) })
        defer { gate.release(); try? FileManager.default.removeItem(at: root) }
        let answer = try #require(source.messages.last), binding = try #require(source.agentBinding)
        let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
        gate.arm()
        let create = Task { await model.createDirectTextBranch(review, title: "Independent") }
        defer { create.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !gate.isWaiting, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate.isWaiting)
        let index = try #require(model.conversations.firstIndex { $0.id == source.id })
        model.conversations[index].agentBinding = .init(accountID: "other", agentID: binding.agentID)
        model.conversations[index].agentBinding = binding
        gate.release()
        #expect(await create.value == nil)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        #expect(try await store.load().map(\.id) == [source.id])
    }

    @Test func boundBranchPreviewExplainsAgentContextInSevenLanguages() async throws {
        let (root, model, source) = try await boundFixture(); defer { try? FileManager.default.removeItem(at: root) }
        let answer = try #require(source.messages.last)
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            for dark in [false, true] {
                let review = try #require(await model.reviewDirectTextBranch(conversationID: source.id, messageID: answer.id))
                defer { review.close() }
                #expect(model.canCreateDirectTextBranch(review))
                try await withUIRenderTurn(language: language) {
                    let host = NSHostingView(rootView: DirectTextBranchView(review: review).environmentObject(model)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    host.frame = .init(x: 0, y: 0, width: 560, height: 840); host.layoutSubtreeIfNeeded()
                    #expect(host.fittingSize.height <= 840)
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    if let output {
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                        try #require(bitmap.representation(using: .png, properties: [:]))
                            .write(to: output.appending(path: "bound-branch-\(language)-\(dark ? "dark" : "light").png"))
                    }
                }
            }
        }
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
