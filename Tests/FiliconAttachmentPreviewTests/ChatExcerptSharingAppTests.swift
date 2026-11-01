import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor ExcerptRequestProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct ExcerptProvider: AIProvider {
    let probe: ExcerptRequestProbe
    let descriptor = ProviderDescriptor(id: "excerpt-fixture", displayName: "Excerpt fixture", requiresAPIKey: false,
                                        supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.textDelta("PASS"))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Reviewed chat excerpt sharing", .serialized, .timeLimit(.minutes(1)))
@MainActor struct ChatExcerptSharingAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let conversation: Conversation
        let target: ChatMessage
        let group: AgentGroup
        let members: [AgentProfile]
        let probe: ExcerptRequestProbe
    }
    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "excerpt-app-\(UUID())")
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let target = ChatMessage(role: .assistant, text: "SELECTED_TEXT @everyone @NotAMember",
            createdAt: date, attachments: [.init(id: String(repeating: "a", count: 64), filename: "DO_NOT_READ.png",
                mimeType: "image/png", byteCount: 12, kind: .image, createdAt: date)],
            reasoningText: "PRIVATE_REASONING_NOT_SHARED")
        var conversation = Conversation(title: "Selected source", messages: [
            .init(role: .user, text: "PRIVATE_OLDER_HISTORY", createdAt: date), target,
            .init(role: .assistant, text: "PRIVATE_LATER_HISTORY", createdAt: date)], updatedAt: date)
        DirectMessageAddressing.assignMissing(in: &conversation)
        try await store.save([conversation], activityAt: date)
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        model.conversations = try await store.load()
        let one = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "OWN_ENGINEER_PERSONA",
            providerID: "excerpt-fixture", modelID: "test"))
        let two = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "OWN_DESIGNER_PERSONA",
            providerID: "excerpt-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Reviewed audience", summary: "", memberIDs: [one.id, two.id]))
        let group = try #require(model.groups.first), probe = ExcerptRequestProbe()
        await model.registry.register(ExcerptProvider(probe: probe))
        return .init(root: root, model: model, conversation: conversation, target: target, group: group, members: [one, two], probe: probe)
    }

    @Test func changedAudienceCanBeReviewedAgainForTheSameGroup() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let excerpt = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        let oldReview = try #require(await f.model.reviewChatExcerpt(excerpt, groupID: f.group.id))
        #expect(f.model.canShareChatExcerpt(oldReview))
        #expect(await f.model.saveGroupSettings(groupID: f.group.id, name: f.group.name,
                                               summary: f.group.summary, memberIDs: [f.members[1].id]))
        #expect(!f.model.canShareChatExcerpt(oldReview))
        #expect(!(await f.model.shareChatExcerpt(oldReview, request: "Discuss", excerptText: "Reviewed draft")))
        #expect(await f.probe.requests.isEmpty)
        oldReview.close()
        let newReview = try #require(await f.model.reviewChatExcerpt(excerpt, groupID: f.group.id))
        expectNoDifference(newReview.members.map(\.id), [f.members[1].id])
        #expect(f.model.canShareChatExcerpt(newReview))
        #expect(await f.model.shareChatExcerpt(newReview, request: "Discuss", excerptText: "Reviewed draft"))
        let shared = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil }?.sharedExcerpt)
        expectNoDifference(shared.text, "Reviewed draft")
        let sent = await f.probe.requests
        #expect(sent.count == 1 && sent.first?.messages.first?.text.contains(f.members[1].id.uuidString) == true)
    }

    @Test func sameShareSheetRereviewsAndSendsToChangedAudience() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let excerpt = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        try await withUIAsyncRenderTurn(language: "en") {
            let host = NSHostingView(rootView: ChatExcerptShareView(excerpt: excerpt, initialGroupID: f.group.id)
                .background(FiliconTheme.canvas).environmentObject(f.model).environment(\.locale, Locale(identifier: "en"))
                .environment(\.colorScheme, .light))
            host.appearance = NSAppearance(named: .aqua)
            host.frame = .init(x: 0, y: 0, width: 560, height: 850)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.contentView = nil; window.close() }
            @MainActor func click(_ point: NSPoint) throws {
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try #require(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(800))
            @MainActor func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
            let editor = try #require(descendants(host).compactMap { $0 as? NSTextView }.first { $0.string == f.target.text })
            window.makeFirstResponder(editor)
            editor.insertText("USER REVIEWED TEXT", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            #expect(await f.model.saveGroupSettings(groupID: f.group.id, name: f.group.name,
                                                   summary: f.group.summary, memberIDs: [f.members[1].id]))
            try await Task.sleep(for: .milliseconds(100))
            // The lower-right share button must reject the stale audience.
            try click(.init(x: 490, y: 36))
            try await Task.sleep(for: .milliseconds(100))
            #expect(f.model.groupMessages[f.group.id, default: []].isEmpty)
            #expect(await f.probe.requests.isEmpty)
            // The retry control is above the footer; it rereads the same group.
            try click(.init(x: 74, y: 75))
            try await Task.sleep(for: .milliseconds(800))
            try click(.init(x: 490, y: 36))
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while f.model.groupMessages[f.group.id, default: []].allSatisfy({ $0.sharedExcerpt == nil }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let shared = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil }?.sharedExcerpt)
            expectNoDifference(shared.text, "USER REVIEWED TEXT")
            let runDeadline = ContinuousClock.now.advanced(by: .seconds(8))
            while f.model.runningGroups.contains(f.group.id), ContinuousClock.now < runDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let requests = await f.probe.requests
            #expect(requests.count == 1 && requests.first?.messages.first?.text.contains(f.members[1].id.uuidString) == true)
        }
    }

    @Test func selectedTextIsReviewedOnceSavedAndSharedWithoutBorrowingPrivateHistoryOrMentionRouting() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let original = try #require(f.model.conversations.first { $0.id == f.conversation.id })
        let snapshot = try #require(f.model.chatExcerpt(conversationID: original.id, messageID: f.target.id))
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        let before = try Data(contentsOf: f.root.appending(path: "groups.json"))
        #expect(f.model.canShareChatExcerpt(review))
        let noRequests = await f.probe.requests
        expectNoDifference(noRequests.count, 0)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "groups.json")), before)
        var posted = 0
        let request = "@Engineer review only this excerpt"
        #expect(await f.model.shareChatExcerpt(review, request: request) { posted += 1 })
        #expect(posted == 1 && !review.isActive && f.model.runningGroups.isEmpty)
        let history = f.model.groupMessages[f.group.id, default: []]
        let shared = try #require(history.first { $0.senderID == nil })
        let originalExcerpt = try GroupChatExcerpt(sourceTitle: snapshot.content.sourceTitle, role: snapshot.content.role, text: snapshot.content.text, omittedMedia: true)
        expectNoDifference(shared.text, request); expectNoDifference(shared.sharedExcerpt, originalExcerpt)
        #expect(shared.images == nil && shared.files == nil && shared.toolActivities.isEmpty && shared.question == nil)
        #expect(!(await f.model.shareChatExcerpt(review, request: request)))
        let requests = await f.probe.requests
        try #require(requests.count == 1)
        #expect(requests[0].messages.first?.text.contains(f.members[0].id.uuidString) == true)
        #expect(requests[0].messages.last?.text == request)
        #expect(requests[0].messages.contains { $0.text.contains("User-shared chat excerpt") && $0.text.contains(f.target.text) })
        #expect(requests[0].messages.contains { $0.text.contains("\"omittedMedia\":true") && $0.text.contains("Never claim to see an excluded attachment") })
        #expect(requests[0].attachmentsByMessageID.isEmpty)
        let encoded = String(reflecting: requests[0])
        for hidden in ["PRIVATE_OLDER_HISTORY", "PRIVATE_LATER_HISTORY", "PRIVATE_REASONING_NOT_SHARED", "DO_NOT_READ.png", "OWN_DESIGNER_PERSONA"] {
            #expect(!encoded.contains(hidden))
        }
        expectNoDifference(f.model.conversations.first { $0.id == original.id }, original)
        let disk = try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: original.id)
        expectNoDifference(disk, original)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        let restored = reopened.groupMessages[f.group.id, default: []]
        expectNoDifference(restored.first { $0.id == shared.id }?.sharedExcerpt, originalExcerpt)
        expectNoDifference(restored.filter { $0.sharedExcerpt != nil }.count, 1)
        #expect(reopened.runningGroups.isEmpty && reopened.pendingAutoReviewApprovals.isEmpty)
        await reopened.registry.register(ExcerptProvider(probe: f.probe))
        await reopened.sendGroupMessage(groupID: f.group.id, text: "@Designer review the shared context")
        let later = await f.probe.requests
        try #require(later.count == 2)
        #expect(later[1].messages.first?.text.contains(f.members[1].id.uuidString) == true)
        #expect(later[1].messages.contains { $0.text.contains("sharedExcerpt") && $0.text.contains(f.target.text) })
        #expect(later[1].messages.contains { $0.text.contains("\"omittedMedia\":true") && $0.text.contains("original attachments are unavailable") })
        #expect(later[1].attachmentsByMessageID.isEmpty)
    }

    @Test func editedExcerptSharesOnlyReviewedTextAndRetainsItsEditedLabelAfterReopening() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try #require(f.model.conversations.first { $0.id == f.conversation.id })
        let snapshot = try #require(f.model.chatExcerpt(conversationID: source.id, messageID: f.target.id))
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(await f.model.shareChatExcerpt(review, request: "@Engineer review", excerptText: "Reviewed safe portion"))
        let message = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil })
        let excerpt = try #require(message.sharedExcerpt)
        expectNoDifference(excerpt.text, "Reviewed safe portion")
        #expect(excerpt.editedByUser && excerpt.omittedMedia)
        let requests = await f.probe.requests
        let sent = String(reflecting: requests)
        #expect(sent.contains("Reviewed safe portion") && sent.contains("editedByUser"))
        for secret in ["SELECTED_TEXT", "PRIVATE_OLDER_HISTORY", "PRIVATE_LATER_HISTORY", "PRIVATE_REASONING_NOT_SHARED"] {
            #expect(!sent.contains(secret))
        }
        expectNoDifference(f.model.conversations.first { $0.id == source.id }, source)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        expectNoDifference(reopened.groupMessages[f.group.id]?.first { $0.id == message.id }?.sharedExcerpt, excerpt)
    }

    @Test func selectedEarlierMessagesAreReviewedTogetherWithoutSharingOtherHistory() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let targetIndex = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        let image = AttachmentMetadata(id: String(repeating: "b", count: 64), filename: "PRIVATE_EXTRA.png",
            mimeType: "image/png", byteCount: 1, kind: .image)
        let chosenUser = ChatMessage(role: .user, text: "SELECTED QUESTION")
        let chosenAssistant = ChatMessage(role: .assistant, text: "SELECTED ANSWER", attachments: [image])
        f.model.conversations[ci].messages.insert(contentsOf: [chosenUser, chosenAssistant], at: targetIndex)
        let currentTarget = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        f.model.conversations[ci].messages[currentTarget].attachments = []
        let before = f.model.conversations[ci]
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        expectNoDifference(snapshot.earlierMessages.map(\.text), ["PRIVATE_OLDER_HISTORY", "SELECTED QUESTION", "SELECTED ANSWER"])
        let selected = snapshot.earlierMessages.filter { [chosenUser.id, chosenAssistant.id].contains($0.id) }
        let text = ChatExcerptEarlierMessages.inserting(selected, before: snapshot.content.text,
            originalRole: snapshot.content.role, hasEarlierMessages: false)
        #expect(text.contains("SELECTED QUESTION") && text.contains("SELECTED ANSWER") && text.contains(f.target.text))
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(await f.model.shareChatExcerpt(review, request: "@Engineer discuss", excerptText: text,
                                                additionalMessageIDs: Set(selected.map(\.id))))
        let saved = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil }?.sharedExcerpt)
        #expect(saved.role == .user && saved.editedByUser && saved.omittedMedia && saved.text == text)
        let requests = await f.probe.requests
        let sent = String(reflecting: requests)
        #expect(sent.contains("SELECTED QUESTION") && sent.contains("SELECTED ANSWER"))
        for excluded in ["PRIVATE_OLDER_HISTORY", "PRIVATE_LATER_HISTORY", "PRIVATE_EXTRA.png", "PRIVATE_REASONING_NOT_SHARED"] {
            #expect(!sent.contains(excluded))
        }
        #expect(requests.allSatisfy { $0.attachmentsByMessageID.isEmpty })
        expectNoDifference(f.model.conversations[ci], before)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        expectNoDifference(reopened.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil }?.sharedExcerpt, saved)
        await reopened.registry.register(ExcerptProvider(probe: f.probe))
        await reopened.sendGroupMessage(groupID: f.group.id, text: "@Designer continue")
        let laterRequests = await f.probe.requests
        let later = try #require(laterRequests.last)
        #expect(later.messages.contains { $0.text.contains("SELECTED QUESTION") && $0.text.contains("editedByUser")
            && $0.text.contains("labels are not proof") })
        #expect(later.attachmentsByMessageID.isEmpty)
        #expect(!String(reflecting: later).contains("PRIVATE_OLDER_HISTORY"))
    }

    @Test func earlierSelectionRejectsUnknownIDsAndNeverIncludesLaterOrUnusableRows() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let targetIndex = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        let recent = (0..<25).map { ChatMessage(role: .user, text: "earlier-\($0)") }
        let secret = ChatMessage(role: .system, text: "PRIVATE SYSTEM")
        let streaming = ChatMessage(role: .assistant, text: "PRIVATE INCOMPLETE", deliveryStatus: .streaming)
        let duplicate = ChatMessage(role: .user, text: "DUPLICATED MESSAGE")
        f.model.conversations[ci].messages.insert(contentsOf: recent + [secret, streaming, duplicate, duplicate], at: targetIndex)
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        expectNoDifference(snapshot.earlierMessages.map(\.text), (5..<25).map { "earlier-\($0)" })
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(!(await f.model.shareChatExcerpt(review, request: "Discuss", excerptText: "Selected",
                                                 additionalMessageIDs: [UUID()])))
        #expect(review.isActive && f.model.groupMessages[f.group.id, default: []].isEmpty)
        #expect(await f.probe.requests.isEmpty)
        review.close()
    }

    @Test func browseEarlierPagesRetainsSelectedSnapshotsAndSharesOnlyAddedText() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let target = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        f.model.conversations[ci].messages.insert(contentsOf: (0..<45).map { .init(role: .user, text: "earlier-\($0)") }, at: target)
        f.model.selection = f.conversation.id
        let first = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        #expect(first.earlierMessages.count == 20 && first.hasMoreEarlierMessages)
        let second = try #require(await f.model.loadMoreChatExcerpt(first))
        #expect(second.earlierMessages.count == 40 && second.hasMoreEarlierMessages)
        expectNoDifference(Array(second.earlierMessages.suffix(20)).map(\.id), first.earlierMessages.map(\.id))
        let third = try #require(await f.model.loadMoreChatExcerpt(second))
        #expect(third.earlierMessages.count == 46 && !third.hasMoreEarlierMessages)
        let selected = try #require(third.earlierMessages.first { $0.text == "earlier-0" })
        let text = ChatExcerptEarlierMessages.inserting([selected], before: third.content.text,
            originalRole: third.content.role, hasEarlierMessages: false)
        let review = try #require(await f.model.reviewChatExcerpt(third, groupID: f.group.id))
        #expect(await f.model.shareChatExcerpt(review, request: "@Engineer discuss", excerptText: text,
                                              additionalMessageIDs: [selected.id]))
        let requests = await f.probe.requests
        let sent = String(reflecting: requests)
        #expect(sent.contains("earlier-0") && !sent.contains("earlier-44") && !sent.contains("PRIVATE_OLDER_HISTORY"))
    }

    @Test(arguments: ["hidden", "anchor", "binding", "selection", "account"])
    func olderContextLoadingRejectsChangedSource(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let target = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        f.model.conversations[ci].messages.insert(contentsOf: (0..<25).map { .init(role: .user, text: "earlier-\($0)") }, at: target)
        f.model.selection = f.conversation.id
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        #expect(snapshot.hasMoreEarlierMessages)
        switch mode {
        case "hidden": f.model.conversations[ci].hiddenAt = Date()
        case "anchor":
            let index = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
            f.model.conversations[ci].messages[index].text = "CHANGED"
        case "binding": f.model.conversations[ci].agentBinding = .init(accountID: "local", agentID: UUID())
        case "selection": f.model.selection = nil
        default:
            await f.model.cancelAutoReviewApprovals(nextAccountID: "other")
            f.model.settings.accountScope = "other"
        }
        #expect(await f.model.loadMoreChatExcerpt(snapshot) == nil)
        #expect(await f.probe.requests.isEmpty)
    }

    @Test func earlierContextLoadsAnOlderDatabasePageOnDemand() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "excerpt-page-app-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let messages = (0..<160).map { ChatMessage(role: .user, text: "saved-\($0)") }
        let chat = Conversation(title: "Long chat", messages: messages)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([chat])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        #expect(model.selection == chat.id && model.selectedConversationHasOlderMessages)
        let loaded = try #require(model.conversations.first { $0.id == chat.id })
        #expect(loaded.messages.count < messages.count)
        let anchor = try #require(loaded.messages.first)
        let snapshot = try #require(model.chatExcerpt(conversationID: chat.id, messageID: anchor.id))
        #expect(snapshot.earlierMessages.isEmpty && snapshot.hasMoreEarlierMessages)
        let older = try #require(await model.loadMoreChatExcerpt(snapshot))
        #expect(!older.earlierMessages.isEmpty)
        #expect(older.earlierMessages.allSatisfy { !loaded.messages.map(\.id).contains($0.id) })
        #expect(older.content.text == anchor.text)
        #expect(model.conversations.first { $0.id == chat.id }?.messages.count == messages.count)
    }

    @Test(arguments: ["none", "local", "remote-file", "remote-gallery"])
    func sharedExcerptReportsOmittedMediaWithoutSharingItsDetails(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let mi = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        let remote = try RemoteAttachmentReference(url: "https://example.invalid/PRIVATE_LOCATOR", alt: "PRIVATE_ALT")
        if mode != "local" { f.model.conversations[ci].messages[mi].attachments = [] }
        if mode == "remote-file" { f.model.conversations[ci].messages[mi].remoteAttachment = remote }
        if mode == "remote-gallery" { f.model.conversations[ci].messages[mi].remoteImages = try RemoteImageGallery(images: [remote]) }
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        #expect(snapshot.content.omittedMedia == (mode != "none"))
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(await f.model.shareChatExcerpt(review, request: "@Engineer discuss"))
        let message = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil })
        #expect(message.sharedExcerpt?.omittedMedia == (mode != "none"))
        let requests = await f.probe.requests
        let sent = String(reflecting: requests)
        #expect(!sent.contains("PRIVATE_LOCATOR") && !sent.contains("PRIVATE_ALT") && !sent.contains("DO_NOT_READ.png"))
        #expect(requests.contains { $0.messages.contains { $0.text.contains("\"omittedMedia\":true") } } == (mode != "none"))
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        #expect(reopened.groupMessages[f.group.id]?.first { $0.id == message.id }?.sharedExcerpt?.omittedMedia == (mode != "none"))
    }

    @Test(arguments: ["", " \n", String(repeating: "a", count: 4_001), String(repeating: "👨‍👩‍👧‍👦", count: 650)])
    func invalidEditedTextDoesNotPostOrConsumeReview(text: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(!(await f.model.shareChatExcerpt(review, request: "Discuss", excerptText: text)))
        #expect(review.isActive && f.model.groupMessages[f.group.id, default: []].isEmpty)
        let requests = await f.probe.requests; #expect(requests.isEmpty)
        review.close()
    }

    @Test(arguments: ["characters", "bytes", "leading-spaces"])
    func longMessageCanBeReviewedAndReducedBeforeSharing(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let mi = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        let original = mode == "characters" ? String(repeating: "PRIVATE_", count: 600) + "SAFE_END"
            : mode == "bytes" ? String(repeating: "👨‍👩‍👧‍👦", count: 650) + "SAFE_END"
            : String(repeating: " ", count: 4_100) + "SAFE_END"
        f.model.conversations[ci].messages[mi].text = original
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        expectNoDifference(snapshot.content.text, original)
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        #expect(!(await f.model.shareChatExcerpt(review, request: "Discuss")))
        #expect(review.isActive && f.model.groupMessages[f.group.id, default: []].isEmpty)
        #expect(await f.model.shareChatExcerpt(review, request: "@Engineer review", excerptText: "SAFE_END"))
        let saved = try #require(f.model.groupMessages[f.group.id]?.first { $0.sharedExcerpt != nil }?.sharedExcerpt)
        expectNoDifference(saved.text, "SAFE_END"); #expect(saved.editedByUser)
        expectNoDifference(f.model.conversations[ci].messages[mi].text, original)
        let requests = await f.probe.requests
        let sent = String(reflecting: requests)
        #expect(sent.contains("SAFE_END") && !sent.contains("PRIVATE_PRIVATE_"))
        #expect(!sent.contains(String(repeating: "👨‍👩‍👧‍👦", count: 10)))
    }

    @Test func sourceSnapshotHasAnExplicitByteLimit() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let mi = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        f.model.conversations[ci].messages[mi].text = String(repeating: "x", count: 262_144)
        #expect(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) != nil)
        f.model.conversations[ci].messages[mi].text += "x"
        #expect(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) == nil)
    }

    @Test func staleOrAmbiguousShareButtonsCannotCaptureAChangedMessage() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let old = try #require(f.model.conversations.first { $0.id == f.conversation.id })
        #expect(f.model.canOfferChatExcerpt(conversation: old, message: f.target))
        let ci = try #require(f.model.conversations.firstIndex { $0.id == old.id })
        f.model.conversations[ci].messages.append(f.target)
        #expect(!f.model.canStartChatExcerpt(conversationID: old.id, messageID: f.target.id))
        #expect(f.model.chatExcerpt(conversationID: old.id, messageID: f.target.id) == nil)
        f.model.conversations[ci].messages.removeAll { $0.id == f.target.id }
        #expect(f.model.chatExcerpt(conversationID: old.id, messageID: f.target.id) == nil)
    }

    @Test(arguments: ["cancel", "account", "membership-aba", "persona-aba", "archived-member", "busy", "invalid-request"])
    func changedAudienceAndCancelledPreviewsNeverPostOrStartModels(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let snapshot = try #require(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id))
        let earlier = try #require(snapshot.earlierMessages.first)
        let review = try #require(await f.model.reviewChatExcerpt(snapshot, groupID: f.group.id))
        if mode == "cancel" { review.close() }
        if mode == "account" {
            await f.model.cancelAutoReviewApprovals(nextAccountID: "other"); f.model.settings.accountScope = "other"
            await f.model.cancelAutoReviewApprovals(nextAccountID: "local"); f.model.settings.accountScope = nil
        }
        if mode == "membership-aba" {
            await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: [f.members[0].id])
            await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: f.group.memberIDs)
        }
        if mode == "persona-aba" {
            var changed = f.members[0]; changed.instructions = "CHANGED_PRIVATE_PERSONA"
            #expect(await f.model.updateAgent(changed))
            #expect(await f.model.updateAgent(f.members[0]))
        }
        if mode == "archived-member" { await f.model.archiveAgent(id: f.members[1].id) }
        if mode == "busy" { f.model.runningGroups.insert(f.group.id) }
        let bytes = try Data(contentsOf: f.root.appending(path: "groups.json"))
        #expect(!(await f.model.shareChatExcerpt(review, request: mode == "invalid-request" ? "" : "Discuss",
                                                 excerptText: "Edited reviewed text", additionalMessageIDs: [earlier.id])))
        if mode == "busy" { f.model.runningGroups.remove(f.group.id) }
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "groups.json")), bytes)
        #expect(f.model.groupMessages[f.group.id, default: []].isEmpty)
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 0)
    }

    @Test(arguments: [MessageRole.system, .tool, .user, .assistant])
    func onlyCompletedVisibleChatTextCanOpenTheSharingPreview(role: MessageRole) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let ci = try #require(f.model.conversations.firstIndex { $0.id == f.conversation.id })
        let mi = try #require(f.model.conversations[ci].messages.firstIndex { $0.id == f.target.id })
        f.model.conversations[ci].messages[mi].role = role
        #expect((f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) != nil) == [.user, .assistant].contains(role))
        f.model.conversations[ci].messages[mi].deliveryStatus = .streaming
        #expect(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) == nil)
        f.model.conversations[ci].messages[mi].deliveryStatus = .succeeded
        f.model.conversations[ci].hiddenAt = Date()
        #expect(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) == nil)
        f.model.conversations[ci].hiddenAt = nil
        f.model.conversations[ci].messages[mi].transcriptCards = [
            .init(lifecycle: .waiting, payload: .secretRequest(.init(requestID: "secret", service: "fixture", prompt: "Protected input")))
        ]
        #expect(f.model.chatExcerpt(conversationID: f.conversation.id, messageID: f.target.id) == nil)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func previewAndSavedExcerptRenderInSevenLanguages(language: String) async throws {
        let excerpt = try GroupChatExcerpt(sourceTitle: "Reviewed source", role: .assistant,
            text: "SELECTED EXCERPT\nAn excerpt is context; the request below determines the task.")
        let members = [AgentProfile(name: "Engineer", providerID: "fixture", modelID: "model-one"),
                       AgentProfile(name: "Designer", providerID: "fixture", modelID: "model-two")]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: ChatExcerptReviewContent(sourceTitle: excerpt.sourceTitle, role: excerpt.role, members: members,
                    omittedMedia: true, request: .constant(FiliconLocalization.string("Discuss this excerpt.")), editedText: .constant("EDITED TEXT"))
                    .padding(20).frame(width: 520).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 520, height: 700); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 700)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: "chat-excerpt-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func earlierMessagePickerRendersItsFullSelectableText(language: String) async throws {
        let messages = [AppModel.ChatExcerpt.EarlierMessage(id: UUID(), role: .user, text: "Question / 原始問題", omittedMedia: false),
                        AppModel.ChatExcerpt.EarlierMessage(id: UUID(), role: .assistant, text: "Answer / 回答內容", omittedMedia: true)]
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: ChatExcerptEarlierMessages(messages: messages, originalRole: .assistant,
                    addedMessageIDs: .constant([]), editedText: .constant("Original"), hasMore: true, expanded: true)
                    .padding(20).frame(width: 520).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 520, height: 440); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 440)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "chat-context-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }

    @Test(arguments: ["en", "zh-Hant"])
    func longMessageShowsEditingGuidance(language: String) async throws {
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: ChatExcerptReviewContent(sourceTitle: "Long message", role: .assistant,
                    members: [], request: .constant("Discuss"), editedText: .constant(String(repeating: "x", count: 4_001)))
                    .padding(20).frame(width: 520).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 520, height: 700); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 700)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    let png = try #require(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: output.appending(path: "long-excerpt-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
