import AppKit
import SwiftUI
import CustomDump
import Foundation
import Testing
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconProviderKit
@testable import Filicon

private final class GroupLinkQuotaBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var armed = false
    private var waiting = false
    var isWaiting: Bool { lock.withLock { waiting } }
    func arm() { lock.withLock { armed = true } }
    func open() { semaphore.signal() }
    func inject(_ point: StorageQuotaFaultPoint) throws {
        let shouldWait = lock.withLock {
            guard armed, point == .afterTemporaryWriteBeforeRename else { return false }
            armed = false; waiting = true; return true
        }
        if shouldWait, semaphore.wait(timeout: .now() + 10) == .timedOut { throw CocoaError(.fileWriteUnknown) }
    }
}
private actor GroupLinkProbe {
    var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}
private actor GroupLinkGate {
    var entered = false
    private var opened = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async { entered = true; if !opened { await withCheckedContinuation { continuation = $0 } } }
    func open() { opened = true; continuation?.resume(); continuation = nil }
}
private struct GroupLinkProvider: InteractiveToolProvider {
    let descriptor = ProviderDescriptor(id: "group-link-fixture", displayName: "Group link fixture", requiresAPIKey: false)
    let probe: GroupLinkProbe
    var gate: GroupLinkGate?
    var heldID: UUID?
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        stream(request, executeTool: { _ in throw CancellationError() })
    }
    func stream(_ request: InferenceRequest, executeTool: @escaping @Sendable (NormalizedToolCall) async throws -> NormalizedToolResult) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                if request.conversationID == heldID, let gate { await gate.hold() }
                continuation.yield(.textDelta(gate == nil ? "REPLY" : "LATE_REPLY_MUST_NOT_SAVE"))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private struct GroupLinkedQuestionProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "group-link-fixture", displayName: "Group link question fixture", requiresAPIKey: false)
    let probe: GroupLinkProbe
    let chatID: UUID
    var answerGate: GroupLinkGate? = nil
    func models() async throws -> [AIModel] { [.init(id: "fixture")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                do {
                    guard request.conversationID == chatID else { continuation.yield(.completed(.stop)); continuation.finish(); return }
                    if request.messages.last(where: { $0.role == .user })?.text != "ASK_LINKED_GROUP" { await answerGate?.hold() }
                    if request.toolExchanges.isEmpty {
                        let asking = request.messages.last(where: { $0.role == .user })?.text == "ASK_LINKED_GROUP"
                        let arguments: [String: Any] = asking
                            ? ["type": "widget", "widget": ["prompt": "Which direction?", "options": [["label": "Yes", "value": "Proceed"]], "allowCustom": true]]
                            : ["text": "ANSWER_RECEIVED"]
                        let call = try NormalizedToolCall(id: "linked-question", name: "SendMessage",
                            argumentsJSON: JSONSerialization.data(withJSONObject: arguments))
                        continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                        continuation.yield(.toolCallCompleted(call)); continuation.yield(.completed(.toolUse))
                    } else { continuation.yield(.completed(.stop)) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Live group context in member private chats", .serialized, .timeLimit(.minutes(1)))
struct GroupContextLinkAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let group: AgentGroup
        let owner: AgentProfile
        let peer: AgentProfile
        let chatID: UUID
        let peerChatID: UUID
        let probe: GroupLinkProbe
    }
    private func fixture(withExcludedTail: Bool = false, withImage: Bool = false, quotaFaultInjector: @escaping StorageQuotaLedger.FaultInjector = { _ in }) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-link-app-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let owner = try await agents.create(name: "Engineer", instructions: "OWN_PRIVATE_PERSONA", providerID: "group-link-fixture", modelID: "fixture")
        let peer = try await agents.create(name: "Designer", instructions: "OTHER_PRIVATE_PERSONA", providerID: "group-link-fixture", modelID: "fixture")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Source group", memberIDs: [owner.id, peer.id])
        let image = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "PRIVATE_LINKED_IMAGE",
            mimeType: "image/png", byteCount: 1, kind: .image, createdAt: Date())
        _ = try await groups.postUserMessage("GROUP_ONE @everyone", groupID: group.id, images: withImage ? [image] : [])
        if withExcludedTail {
            let excerpt = try GroupChatExcerpt(sourceTitle: "Private chat", role: .user, text: "PRIVATE_EXCLUDED_TEXT")
            _ = try await groups.postUserMessage("EXCLUDED_SHARED_REQUEST", groupID: group.id, sharedExcerpt: excerpt)
        }
        var chat = Conversation(title: "Engineer DM", providerID: owner.providerID, modelID: owner.modelID,
            messages: [.init(role: .user, text: "OWN_PRIVATE_HISTORY")])
        chat.agentBinding = .init(accountID: "local", agentID: owner.id)
        var peerChat = Conversation(title: "Designer DM", providerID: peer.providerID, modelID: peer.modelID,
            messages: [.init(role: .user, text: "OTHER_PRIVATE_HISTORY")])
        peerChat.agentBinding = .init(accountID: "local", agentID: peer.id)
        let store = ConversationStore(fileURL: root.appending(path: "conversations.json"))
        try await store.save([chat, peerChat])
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false, quotaFaultInjector: quotaFaultInjector), probe = GroupLinkProbe()
        await model.registry.register(GroupLinkProvider(probe: probe))
        await model.bootstrap(); await model.setAutomationRuntimeActive(false)
        model.selection = chat.id; try await model.loadAllMessages(for: chat.id); await model.refreshModels()
        try await waitUntil { !model.isLoadingModels && model.selectedConversationConfigurationError == nil }
        return .init(root: root, model: model, group: group, owner: owner, peer: peer, chatID: chat.id, peerChatID: peerChat.id, probe: probe)
    }
    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !(await predicate()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await predicate(), sourceLocation: sourceLocation)
    }
    private func send(_ text: String, model: AppModel, conversationID: UUID) async throws {
        // This fixture tests the direct Send host. Hydrate its explicit native
        // selection once instead of also starting the view's navigation task.
        model.selection = conversationID; try await model.loadAllMessages(for: conversationID); await model.refreshModels()
        try await waitUntil { !model.isLoadingModels && model.selectedConversationConfigurationError == nil }
        model.draft = text; model.send()
        try await waitUntil { !model.isConversationWorking(conversationID) }
        try #require(model.conversations.first(where: { $0.id == conversationID })?.messages.contains(where: { $0.role == .user && $0.text == text }) == true,
            "Input \(text) was not saved. Error: \(model.errorMessage ?? "none"); configuration: \(model.selectedConversationConfigurationError ?? "none")")
    }
    private func saveLink(_ f: Fixture) async throws -> GroupContextLink {
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        #expect(review.context?.entries.map(\.text) == ["GROUP_ONE @everyone"])
        try #require(f.model.saveGroupContextLink(review))
        #expect(!f.model.saveGroupContextLink(review))
        return review.link
    }

    @Test func latePreparationIsDiscardedWithoutOverwritingTheNewSelection() async throws {
        let preparation = GroupContextReviewPreparation<String>()
        let oldGate = GroupLinkGate(), newGate = GroupLinkGate()
        defer { preparation.cancel(); Task { await oldGate.open(); await newGate.open() } }
        var accepted: [String] = [], discarded: [String] = []
        let oldStarted = preparation.start(load: { await oldGate.hold(); return "old" },
            accept: { accepted.append($0 ?? "failure") }, discard: { discarded.append($0) })
        #expect(oldStarted)
        try await waitUntil { await oldGate.entered }
        let duplicateStarted = preparation.start(load: { "duplicate" },
            accept: { accepted.append($0 ?? "failure") }, discard: { discarded.append($0) })
        #expect(!duplicateStarted && preparation.isPreparing)
        preparation.cancel()
        let newStarted = preparation.start(load: { await newGate.hold(); return "new" },
            accept: { accepted.append($0 ?? "failure") }, discard: { discarded.append($0) })
        #expect(newStarted)
        try await waitUntil { await newGate.entered }
        await oldGate.open()
        try await waitUntil { discarded == ["old"] }
        #expect(preparation.isPreparing && accepted.isEmpty)
        await newGate.open()
        try await waitUntil { accepted == ["new"] }
        #expect(!preparation.isPreparing)
        expectNoDifference(discarded, ["old"])
    }

    @Test func disappearingPreparationDiscardsAResultThatArrivesAfterItsOwnerIsReleased() async throws {
        let gate = GroupLinkGate()
        defer { Task { await gate.open() } }
        var accepted: [String] = [], discarded: [String] = []
        var preparation: GroupContextReviewPreparation<String>? = .init()
        weak var weakPreparation = preparation
        let started = try #require(preparation).start(load: { await gate.hold(); return "late" },
            accept: { accepted.append($0 ?? "failure") }, discard: { discarded.append($0) })
        #expect(started)
        try await waitUntil { await gate.entered }
        preparation?.cancel(); preparation = nil
        #expect(weakPreparation == nil)
        await gate.open()
        try await waitUntil { discarded == ["late"] }
        #expect(accepted.isEmpty)
    }

    @Test func lateRealReviewCannotCloseOrReplaceTheNewConfirmation() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let preparation = GroupContextReviewPreparation<AppModel.GroupContextReview>()
        let oldGate = GroupLinkGate(), newGate = GroupLinkGate()
        defer { preparation.cancel(); Task { await oldGate.open(); await newGate.open() } }
        var old: AppModel.GroupContextReview?, fresh: AppModel.GroupContextReview?, accepted: AppModel.GroupContextReview?
        var discarded = 0
        preparation.start(load: {
            let review = await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id)
            old = review; await oldGate.hold(); return review
        }, accept: { accepted = $0 }, discard: { f.model.endGroupContextReview($0); discarded += 1 })
        try await waitUntil { await oldGate.entered }
        try #require(old != nil)
        preparation.cancel()
        preparation.start(load: {
            let review = await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id)
            fresh = review; await newGate.hold(); return review
        }, accept: { accepted = $0 }, discard: { f.model.endGroupContextReview($0); discarded += 1 })
        try await waitUntil { await newGate.entered }
        let latest = try #require(fresh)
        await oldGate.open()
        try await waitUntil { discarded == 1 }
        #expect(preparation.isPreparing && accepted == nil && f.model.canSaveGroupContextLink(latest))
        await newGate.open()
        try await waitUntil { accepted != nil }
        #expect(accepted === latest && f.model.saveGroupContextLink(latest))
        let requests = await f.probe.requests; #expect(requests.isEmpty)
    }

    @Test func reviewAndHumanTurnReportExcludedLatestGroupMessagesWithoutSharingThem() async throws {
        let f = try await fixture(withExcludedTail: true); defer { try? FileManager.default.removeItem(at: f.root) }
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        let context = try #require(review.context)
        expectNoDifference(context.entries.map(\.text), ["GROUP_ONE @everyone"])
        expectNoDifference(context.omittedMessageCount, 1)
        try #require(f.model.saveGroupContextLink(review))
        try await send("PRIVATE_REQUEST", model: f.model, conversationID: f.chatID)
        let request = try #require(await f.probe.requests.last { $0.conversationID == f.chatID })
        let linked = try #require(request.messages.first { $0.text.contains("User-approved linked group context follows") })
        #expect(linked.text.contains("\"omittedMessageCount\":1"))
        #expect(!linked.text.contains("PRIVATE_EXCLUDED_TEXT") && !linked.text.contains("EXCLUDED_SHARED_REQUEST"))
    }

    @Test func replacingAReviewInvalidatesOnlyTheOldConfirmation() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let old = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        let fresh = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        #expect(!f.model.canSaveGroupContextLink(old))
        f.model.endGroupContextReview(old)
        #expect(f.model.canSaveGroupContextLink(fresh))
        #expect(f.model.saveGroupContextLink(fresh))
        expectNoDifference(f.model.groupContextLink(conversationID: f.chatID), fresh.link)
        let requests = await f.probe.requests; #expect(requests.isEmpty)
    }

    @Test func failedDurableReviewCanBeRetriedAfterTheChatReturns() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let current = f.model.conversations
        let store = ConversationStore(fileURL: f.root.appending(path: "conversations.json"))
        try await store.delete(id: f.chatID)
        #expect(f.model.groupContextSources(conversationID: f.chatID).contains { $0.id == f.group.id })
        #expect(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id) == nil)
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        try await store.save(current)
        let fresh = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        #expect(f.model.saveGroupContextLink(fresh))
        let requests = await f.probe.requests; #expect(requests.isEmpty)
    }

    @Test func confirmedLinkReadsFreshTextOnLaterHumanTurnsAndSurvivesReopeningWithoutCopyingPrivateHistory() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let groupBytes = try Data(contentsOf: f.root.appending(path: "groups.json"))
        let link = try await saveLink(f)
        let before = await f.probe.requests; #expect(before.isEmpty)
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "groups.json")), groupBytes)
        try await send("PRIVATE_QUESTION_ONE", model: f.model, conversationID: f.chatID)
        let firstRequests = await f.probe.requests.filter { request in
            request.conversationID == f.chatID && request.messages.contains { $0.role == .user && $0.text == "PRIVATE_QUESTION_ONE" }
        }
        expectNoDifference(firstRequests.count, 2)
        let first = try #require(firstRequests.first)
        #expect(first.messages.last?.text == "PRIVATE_QUESTION_ONE")
        let snapshot = try #require(first.messages.first { $0.text.contains("User-approved linked group context follows") })
        #expect(snapshot.role == .assistant && snapshot.text.contains("GROUP_ONE"))
        #expect(!String(reflecting: first).contains("OTHER_PRIVATE_PERSONA"))
        #expect(!String(reflecting: first).contains("OTHER_PRIVATE_HISTORY"))
        #expect(first.attachmentsByMessageID.isEmpty)
        let firstReminder = try #require(firstRequests.last)
        #expect(firstReminder.messages.last?.text.contains("reminder for the same direct conversation") == true)
        #expect(firstReminder.messages.contains { $0.text == snapshot.text })
        #expect(firstReminder.toolExchanges.contains { $0.assistantText == "REPLY" })
        #expect(!String(reflecting: firstReminder).contains("OTHER_PRIVATE_PERSONA"))
        #expect(!String(reflecting: firstReminder).contains("OTHER_PRIVATE_HISTORY"))
        expectNoDifference(firstReminder.tools.map(\.name), ["SendMessage"])
        #expect(!f.model.conversations.first(where: { $0.id == f.chatID })!.messages.contains { $0.text.contains("GROUP_ONE") })
        await f.model.sendGroupMessage(groupID: f.group.id, text: "FRESH_GROUP_TEXT")
        let restarted = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), laterProbe = GroupLinkProbe()
        await restarted.registry.register(GroupLinkProvider(probe: laterProbe)); await restarted.bootstrap()
        await restarted.setAutomationRuntimeActive(false)
        expectNoDifference(restarted.groupContextLink(conversationID: f.chatID), link)
        #expect(!restarted.isConversationWorking(f.chatID))
        try await send("PRIVATE_QUESTION_TWO", model: restarted, conversationID: f.chatID)
        let secondRequests = await laterProbe.requests.filter { request in
            request.conversationID == f.chatID && request.messages.contains { $0.role == .user && $0.text == "PRIVATE_QUESTION_TWO" }
        }
        expectNoDifference(secondRequests.count, 2)
        let second = try #require(secondRequests.first)
        #expect(second.messages.contains { $0.text.contains("FRESH_GROUP_TEXT") })
        #expect(second.messages.last?.text == "PRIVATE_QUESTION_TWO")
        let secondReminder = try #require(secondRequests.last)
        #expect(secondReminder.messages.last?.text.contains("reminder for the same direct conversation") == true)
        #expect(secondReminder.messages.contains { $0.text.contains("FRESH_GROUP_TEXT") })
        #expect(secondReminder.toolExchanges.contains { $0.assistantText == "REPLY" })
        expectNoDifference(secondReminder.tools.map(\.name), ["SendMessage"])
        try await send("PEER_QUESTION", model: restarted, conversationID: f.peerChatID)
        let other = try #require(await laterProbe.requests.last { $0.conversationID == f.peerChatID })
        #expect(!other.messages.contains { $0.text.contains("User-approved linked group context follows") || $0.text.contains("OWN_PRIVATE_HISTORY") })
        restarted.removeGroupContextLink(conversationID: f.chatID)
        try await send("AFTER_UNLINK", model: restarted, conversationID: f.chatID)
        let after = try #require(await laterProbe.requests.last { $0.conversationID == f.chatID })
        #expect(!after.messages.contains { $0.text.contains("User-approved linked group context follows") })
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
    }

    @Test func anotherHostUnlinkPreventsTheNextPrivateTurnFromReadingGroupText() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let link = try await saveLink(f)
        let second = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), probe = GroupLinkProbe()
        await second.registry.register(GroupLinkProvider(probe: probe)); await second.bootstrap()
        await second.setAutomationRuntimeActive(false)
        expectNoDifference(second.groupContextLink(conversationID: f.chatID), link)
        try await send("BEFORE_REMOTE_UNLINK", model: second, conversationID: f.chatID)
        let first = try #require(await probe.requests.last { $0.conversationID == f.chatID })
        #expect(first.messages.contains { $0.text.contains("User-approved linked group context follows") })
        f.model.removeGroupContextLink(conversationID: f.chatID)
        try await send("AFTER_REMOTE_UNLINK", model: second, conversationID: f.chatID)
        let requests = await probe.requests.filter { $0.conversationID == f.chatID }
        let after = try #require(requests.first { $0.messages.last(where: { $0.role == .user })?.text == "AFTER_REMOTE_UNLINK" })
        #expect(!after.messages.contains { $0.text.contains("User-approved linked group context follows") || $0.text.contains("GROUP_ONE") })
        #expect(second.groupContextLink(conversationID: f.chatID) == nil)
    }

    @Test func anotherHostUnlinkDiscardsALateReplyFromAnAlreadyStartedTurn() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        let second = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), probe = GroupLinkProbe(), gate = GroupLinkGate()
        defer { second.cancel(); Task { await gate.open() } }
        await second.registry.register(GroupLinkProvider(probe: probe, gate: gate, heldID: f.chatID)); await second.bootstrap()
        await second.setAutomationRuntimeActive(false)
        second.selection = f.chatID; try await second.loadAllMessages(for: f.chatID); await second.refreshModels()
        try await waitUntil { !second.isLoadingModels && second.selectedConversationConfigurationError == nil }
        second.draft = "ALREADY_STARTED"; second.send()
        try await waitUntil { await gate.entered }
        let sent = try #require(await probe.requests.last { $0.conversationID == f.chatID })
        #expect(sent.messages.contains { $0.text.contains("User-approved linked group context follows") })
        f.model.removeGroupContextLink(conversationID: f.chatID)
        await gate.open()
        try await waitUntil { !second.isConversationWorking(f.chatID) }
        let durable = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: f.chatID))
        #expect(!durable.messages.contains { $0.text == "LATE_REPLY_MUST_NOT_SAVE" })
    }

    @Test func unreadableDurableLinkNeverFallsBackToTheCachedPermission() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        try Data("invalid JSON".utf8).write(to: f.root.appending(path: "group-context-links.json"), options: .atomic)
        try await send("AFTER_INVALID_LINK", model: f.model, conversationID: f.chatID)
        let requests = await f.probe.requests
        #expect(requests.isEmpty)
    }

    @Test(arguments: ["membership", "persona", "archived", "hidden"])
    func anotherHostChangingDurableAuthorityCannotUseAnUnseenOldLink(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        #expect(other.groupContextLink(conversationID: f.chatID) == nil)
        _ = try await saveLink(f)
        if mode == "membership" { await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id]) }
        if mode == "persona" {
            var changed = f.owner; changed.instructions = "CHANGED_IN_OTHER_HOST"
            #expect(await other.updateAgent(changed))
        }
        if mode == "archived" { await other.archiveAgent(id: f.owner.id) }
        if mode == "hidden" { #expect(await other.saveBoundConversationVisibility(id: f.chatID, hidden: true)) }
        // The other host opened before the link existed, so the revocation
        // must consult durable state rather than only its cached list.
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        try await send("AFTER_OTHER_HOST_CHANGE", model: f.model, conversationID: f.chatID)
        let request = try #require(await f.probe.requests.last { $0.conversationID == f.chatID })
        #expect(!request.messages.contains { $0.text.contains("User-approved linked group context follows") })
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
    }

    @Test(arguments: ["membership", "settings", "persona", "archived", "hidden"])
    func authorityChangesStopWhenUnseenLinksCannotBeRead(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        _ = try await saveLink(f)
        let file = f.root.appending(path: "group-context-links.json"), broken = Data("invalid links".utf8)
        try broken.write(to: file, options: .atomic)
        switch mode {
        case "membership": await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id])
        case "settings":
            #expect(!(await other.saveGroupSettings(groupID: f.group.id, name: f.group.name, summary: f.group.summary, memberIDs: [f.owner.id])))
        case "persona":
            var changed = f.owner; changed.instructions = "MUST_NOT_SAVE"
            #expect(!(await other.updateAgent(changed)))
        case "archived": await other.archiveAgent(id: f.owner.id)
        default: #expect(!(await other.saveBoundConversationVisibility(id: f.chatID, hidden: true)))
        }
        expectNoDifference(other.groups.first { $0.id == f.group.id }?.memberIDs, f.group.memberIDs)
        expectNoDifference(other.agents.first { $0.id == f.owner.id }?.instructions, f.owner.instructions)
        #expect(other.agents.first { $0.id == f.owner.id }?.archivedAt == nil)
        #expect(other.agentSidebarVisibility.first { $0.conversationID == f.chatID }?.hidden != true)
        expectNoDifference(try Data(contentsOf: file), broken)
    }

    @Test(arguments: ["membership", "settings", "persona", "archived", "hidden"])
    func anotherHostChangingAndRestoringAuthorityCannotReviveAnUnseenLink(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        #expect(other.groupContextLink(conversationID: f.chatID) == nil)
        _ = try await saveLink(f)
        switch mode {
        case "membership":
            await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id])
            await other.updateGroupMembers(groupID: f.group.id, memberIDs: f.group.memberIDs)
        case "settings":
            #expect(await other.saveGroupSettings(groupID: f.group.id, name: f.group.name, summary: f.group.summary, memberIDs: [f.owner.id]))
            #expect(await other.saveGroupSettings(groupID: f.group.id, name: f.group.name, summary: f.group.summary, memberIDs: f.group.memberIDs))
        case "persona":
            var changed = f.owner; changed.instructions = "TEMPORARY_OTHER_HOST_PERSONA"
            #expect(await other.updateAgent(changed))
            #expect(await other.updateAgent(f.owner))
        case "archived":
            await other.archiveAgent(id: f.owner.id); await other.restoreAgent(id: f.owner.id)
        default:
            #expect(await other.saveBoundConversationVisibility(id: f.chatID, hidden: true))
            #expect(await other.saveBoundConversationVisibility(id: f.chatID, hidden: false))
        }
        let durable = try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json"))
        #expect(durable.links().isEmpty)
        try await send("AFTER_OTHER_HOST_RESTORE", model: f.model, conversationID: f.chatID)
        let request = try #require(await f.probe.requests.last { $0.conversationID == f.chatID })
        #expect(!request.messages.contains { $0.text.contains("User-approved linked group context follows") })
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
    }

    @Test(arguments: ["other-agent", "group-text"])
    func unrelatedDurableChangesDoNotRevokeTheReviewedLink(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), otherProbe = GroupLinkProbe()
        await other.registry.register(GroupLinkProvider(probe: otherProbe)); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        let link = try await saveLink(f)
        if mode == "other-agent" {
            var changed = f.peer; changed.instructions = "OTHER_AGENT_UPDATED"
            #expect(await other.updateAgent(changed))
        } else { await other.sendGroupMessage(groupID: f.group.id, text: "OTHER_HOST_GROUP_TEXT") }
        try await send("VALID_LINKED_REQUEST", model: f.model, conversationID: f.chatID)
        let request = try #require(await f.probe.requests.last { $0.conversationID == f.chatID })
        #expect(request.messages.contains { $0.text.contains("User-approved linked group context follows") })
        if mode == "group-text" {
            #expect(request.messages.contains { $0.text.contains("OTHER_HOST_GROUP_TEXT") })
        }
        expectNoDifference(f.model.groupContextLink(conversationID: f.chatID), link)
    }

    @Test func reviewIncludesTheLatestGroupTextSavedByAnotherHost() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        await other.sendGroupMessage(groupID: f.group.id, text: "LATEST_REVIEW_TEXT")
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        defer { f.model.endGroupContextReview(review) }
        #expect(review.context?.entries.contains { $0.text == "LATEST_REVIEW_TEXT" } == true)
    }

    @Test(arguments: ["agents.json", "groups.json"])
    func unreadableDurableAuthorityNeverFallsBackToTheCachedState(file: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        try Data("invalid JSON".utf8).write(to: f.root.appending(path: file), options: .atomic)
        try await send("AFTER_INVALID_AUTHORITY", model: f.model, conversationID: f.chatID)
        let requests = await f.probe.requests
        #expect(requests.isEmpty)
    }

    @Test func reviewDoesNotOfferAStaleGroupAudienceFromAnotherHost() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id])
        #expect(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id) == nil)
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        let requests = await f.probe.requests; #expect(requests.isEmpty)
    }

    @Test(arguments: ["membership", "persona", "hidden", "archived"])
    func reviewCannotSaveAfterAnotherHostChangesAndRestoresItsAuthority(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        switch mode {
        case "membership":
            await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id])
            await other.updateGroupMembers(groupID: f.group.id, memberIDs: f.group.memberIDs)
        case "persona":
            var changed = f.owner; changed.instructions = "TEMPORARY_PERSONA"
            #expect(await other.updateAgent(changed)); #expect(await other.updateAgent(f.owner))
        case "hidden":
            #expect(await other.saveBoundConversationVisibility(id: f.chatID, hidden: true))
            #expect(await other.saveBoundConversationVisibility(id: f.chatID, hidden: false))
        default: await other.archiveAgent(id: f.owner.id); await other.restoreAgent(id: f.owner.id)
        }
        #expect(!f.model.saveGroupContextLink(review))
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
    }

    @Test func linkedGroupTextDoesNotShareMediaMetadataOrBytes() async throws {
        let f = try await fixture(withImage: true); defer { try? FileManager.default.removeItem(at: f.root) }
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        #expect(review.context?.entries.first?.omittedMedia == false)
        #expect(f.model.saveGroupContextLink(review))
        try await send("Review the group", model: f.model, conversationID: f.chatID)
        let request = try #require(await f.probe.requests.first { $0.conversationID == f.chatID })
        let context = try #require(request.messages.first { $0.text.contains("User-approved linked group context follows") })
        #expect(!context.text.contains("\"omittedMedia\":"))
        #expect(context.text.contains("original attachments are not available"))
        #expect(request.attachmentsByMessageID.isEmpty)
        #expect(!String(reflecting: request).contains("PRIVATE_LINKED_IMAGE"))
    }

    @Test func reviewCannotBeginWhileVisibilityWriteIsSuspended() async throws {
        let barrier = GroupLinkQuotaBarrier()
        let f = try await fixture(quotaFaultInjector: { try barrier.inject($0) })
        defer { barrier.open(); try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        barrier.arm()
        let hiding = Task { await f.model.saveBoundConversationVisibility(id: f.chatID, hidden: true) }
        try await waitUntil { barrier.isWaiting }
        #expect(await other.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id) == nil)
        barrier.open()
        #expect(await hiding.value)
        #expect(await other.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id) == nil)
    }

    @Test func reviewCannotBeginDuringAnotherHostAuthorityWrite() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json"))
        let mutation = try other.beginAuthorityMutation(matching: .group(f.group.id))
        defer { mutation.fence.close() }
        #expect(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id) == nil)
        mutation.fence.close()
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        #expect(f.model.saveGroupContextLink(review))
    }

    @Test(arguments: ["membership", "persona"])
    func authorityIsRecheckedAfterTheLinkedTurnWaitsForItsAgentLane(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.registry.register(GroupLinkProvider(probe: GroupLinkProbe())); await other.bootstrap()
        await other.setAutomationRuntimeActive(false)
        _ = try await saveLink(f)
        let gate = GroupLinkGate()
        let blocker = Task { try await f.model.agentExecutionScheduler.withExclusiveAccess(agentID: f.owner.id, lane: .user) {
            await gate.hold()
        } }
        defer { blocker.cancel(); f.model.cancel(); Task { await gate.open() } }
        try await waitUntil { await gate.entered }
        f.model.draft = "WAITING_LINKED_REQUEST"; f.model.send()
        try await waitUntil { await f.model.agentExecutionScheduler.snapshot(agentID: f.owner.id).queuedCount == 1 }
        if mode == "membership" { await other.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id]) }
        else {
            var changed = f.owner; changed.instructions = "CHANGED_WHILE_QUEUED"
            #expect(await other.updateAgent(changed))
        }
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        await gate.open(); try await blocker.value
        try await waitUntil { !f.model.isConversationWorking(f.chatID) }
        let requests = await f.probe.requests
        #expect(requests.isEmpty)
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
    }

    @Test(arguments: ["option", "custom", "dismiss", "unlinked"])
    func answeringLocalQuestionUsesFreshLinkedTextOnlyWhileConsentRemains(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        await f.model.registry.register(GroupLinkedQuestionProvider(probe: f.probe, chatID: f.chatID))
        try await send("ASK_LINKED_GROUP", model: f.model, conversationID: f.chatID)
        let chat = try #require(f.model.conversations.first { $0.id == f.chatID })
        let row = try #require(chat.messages.first { $0.transcriptCards.contains { $0.directQuestion != nil } })
        let card = try #require(row.transcriptCards.first { $0.directQuestion != nil })
        let question = try #require(card.directQuestion)
        let firstRequests = await f.probe.requests.filter { $0.conversationID == f.chatID }
        let initial = try #require(firstRequests.first)
        #expect(initial.messages.contains { $0.text.contains("User-approved linked group context follows") && $0.text.contains("GROUP_ONE") })
        await f.model.sendGroupMessage(groupID: f.group.id, text: "FRESH_QUESTION_GROUP_TEXT")
        if mode == "unlinked" { f.model.removeGroupContextLink(conversationID: f.chatID) }
        let answer: AgentQuestionAnswer = mode == "custom" ? .custom("A different choice") : mode == "dismiss" ? .dismissed : .option(0)
        await f.model.directQuestionAnswered(conversationID: f.chatID, messageID: row.id, cardID: card.id, answer: answer)
        try await waitUntil { !f.model.isConversationWorking(f.chatID) }
        let requests = await f.probe.requests.filter { $0.conversationID == f.chatID }
        let answerText = try question.question.reply(for: answer)
        let resumed = try #require(requests.first { $0.messages.last(where: { $0.role == .user })?.text == answerText })
        let linked = resumed.messages.filter { $0.text.contains("User-approved linked group context follows") }
        if mode == "unlinked" { #expect(linked.isEmpty) }
        else {
            expectNoDifference(linked.count, 1)
            let context = try #require(linked.first)
            #expect(context.role == .assistant && context.text.contains("FRESH_QUESTION_GROUP_TEXT"))
        }
        #expect(!String(reflecting: resumed).contains("OTHER_PRIVATE_HISTORY"))
        let durable = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: f.chatID))
        let resolved = try #require(durable.messages.first { $0.id == row.id }?.transcriptCards.first { $0.id == card.id }?.directQuestion)
        expectNoDifference(resolved.answer, answer)
        #expect(!durable.messages.contains { $0.text.contains("User-approved linked group context follows") })
    }

    @Test(arguments: ["unlink", "membership-aba"])
    func revokingLinkedContextDuringQuestionContinuationCancelsLateReply(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        await f.model.registry.register(GroupLinkedQuestionProvider(probe: f.probe, chatID: f.chatID))
        try await send("ASK_LINKED_GROUP", model: f.model, conversationID: f.chatID)
        let chat = try #require(f.model.conversations.first { $0.id == f.chatID })
        let row = try #require(chat.messages.first { $0.transcriptCards.contains { $0.directQuestion != nil } })
        let card = try #require(row.transcriptCards.first { $0.directQuestion != nil })
        let gate = GroupLinkGate()
        defer { f.model.cancel(); Task { await gate.open() } }
        await f.model.registry.register(GroupLinkedQuestionProvider(probe: f.probe, chatID: f.chatID, answerGate: gate))
        await f.model.directQuestionAnswered(conversationID: f.chatID, messageID: row.id, cardID: card.id, answer: .option(0))
        try await waitUntil { await gate.entered }
        let resumed = try #require(await f.probe.requests.last { $0.conversationID == f.chatID })
        #expect(resumed.messages.contains { $0.text.contains("User-approved linked group context follows") })
        if mode == "unlink" { f.model.removeGroupContextLink(conversationID: f.chatID) }
        else { try await mutate(mode, fixture: f) }
        await gate.open()
        try await waitUntil { !f.model.isConversationWorking(f.chatID) }
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
        let durable = try #require(try await ConversationStore(fileURL: f.root.appending(path: "conversations.json")).conversation(id: f.chatID))
        #expect(!durable.messages.contains { $0.text == "ANSWER_RECEIVED" })
        expectNoDifference(durable.messages.first { $0.id == row.id }?.transcriptCards.first { $0.id == card.id }?.directQuestion?.answer, .option(0))
    }

    @Test(arguments: ["cancel", "account-aba", "membership-aba", "persona-aba", "binding-aba", "duplicate-aba", "reasoning-aba", "archive", "busy"])
    func staleReviewCannotSaveConsentOrRunAnAgent(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let review = try #require(await f.model.reviewGroupContextLink(conversationID: f.chatID, groupID: f.group.id))
        if mode == "cancel" { f.model.endGroupContextReview(review) }
        if mode == "account-aba" {
            await f.model.cancelAutoReviewApprovals(nextAccountID: "other"); f.model.settings.accountScope = "other"
            await f.model.cancelAutoReviewApprovals(nextAccountID: "local"); f.model.settings.accountScope = nil
        }
        try await mutate(mode, fixture: f)
        #expect(!f.model.saveGroupContextLink(review))
        if mode == "busy" { f.model.running.remove(f.chatID) }
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        let requests = await f.probe.requests; #expect(requests.isEmpty)
    }

    private func mutate(_ mode: String, fixture f: Fixture) async throws {
        if mode == "membership-aba" {
            await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: [f.owner.id])
            await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: f.group.memberIDs)
        }
        if mode == "persona-aba" {
            var changed = f.owner; changed.instructions = "CHANGED_PRIVATE_PERSONA"
            #expect(await f.model.updateAgent(changed)); #expect(await f.model.updateAgent(f.owner))
        }
        if mode == "archive" { await f.model.archiveAgent(id: f.owner.id) }
        if mode == "duplicate-aba" {
            var duplicate = Conversation(providerID: f.owner.providerID, modelID: f.owner.modelID)
            duplicate.agentBinding = .init(accountID: "local", agentID: f.owner.id)
            f.model.conversations.append(duplicate)
            f.model.conversations.removeAll { $0.id == duplicate.id }
        }
        if mode == "binding-aba" || mode == "reasoning-aba" {
            let index = try #require(f.model.conversations.firstIndex { $0.id == f.chatID })
            if mode == "binding-aba" {
                let binding = f.model.conversations[index].agentBinding
                f.model.conversations[index].agentBinding = nil; f.model.conversations[index].agentBinding = binding
            } else {
                f.model.conversations[index].reasoningEffort = .high; f.model.conversations[index].reasoningEffort = .disabled
            }
        }
        if mode == "hide-aba" {
            #expect(await f.model.saveBoundConversationVisibility(id: f.chatID, hidden: true))
            #expect(await f.model.saveBoundConversationVisibility(id: f.chatID, hidden: false))
        }
        if mode == "busy" { f.model.running.insert(f.chatID) }
    }

    @Test(arguments: ["unlink", "membership-aba", "persona-aba", "binding-aba", "duplicate-aba", "reasoning-aba", "hide-aba"])
    func revokingAStoredLinkCancelsItsInFlightTurnAndCannotBeRestoredByABA(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await saveLink(f)
        let gate = GroupLinkGate()
        defer { f.model.cancel(); Task { await gate.open() } }
        await f.model.registry.register(GroupLinkProvider(probe: f.probe, gate: gate, heldID: f.chatID))
        await f.model.refreshModels()
        try await waitUntil { !f.model.isLoadingModels && f.model.selectedConversationConfigurationError == nil }
        f.model.draft = "HELD_PRIVATE_QUESTION"; f.model.send()
        try await waitUntil { await gate.entered }
        if mode == "unlink" { f.model.removeGroupContextLink(conversationID: f.chatID) }
        else { try await mutate(mode, fixture: f) }
        await gate.open()
        try await waitUntil { !f.model.isConversationWorking(f.chatID) }
        #expect(f.model.groupContextLink(conversationID: f.chatID) == nil)
        #expect(try GroupContextLinkStore(url: f.root.appending(path: "group-context-links.json")).links().isEmpty)
        #expect(!f.model.conversations.first(where: { $0.id == f.chatID })!.messages.contains { $0.text.contains("LATE_REPLY_MUST_NOT_SAVE") })
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func fullOngoingSharingConsentRendersInSevenLanguages(language: String) async throws {
        let context = try GroupForkContext(sourceGroupName: "Source team",
            entries: [.init(sourceTitle: "", role: .user, text: "CURRENT GROUP TASK"),
                      .init(sourceTitle: "Engineer", role: .assistant, text: "CURRENT GROUP RESULT")], omittedMessageCount: 3)
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: GroupContextReviewContent(groupName: "Source team", agentName: "Engineer",
                    provider: "fixture-provider", modelName: "fixture-model", context: context)
                    .padding(20).frame(width: 560).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 560, height: 900); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 900)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path:
                        "group-context-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
