import Foundation
import AppKit
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor DraftMessageProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct DraftMessageProvider: AIProvider {
    let probe: DraftMessageProbe
    let descriptor = ProviderDescriptor(id: "draft-test", displayName: "Draft fixture", requiresAPIKey: false,
                                        supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "vision", capabilities: .init(inputModalities: [.text, .image]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                continuation.yield(.textDelta("Result from the new request"))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@Suite("Agent messaging app integration")
struct AgentMessagingAppIntegrationTests {
    private struct DraftFixture {
        let root: URL
        let sender: AgentProfile
        let recipient: AgentProfile
        let message: AgentMessage
        let image: AttachmentMetadata
        let bytes: Data
    }

    @MainActor private func draftFixture(state: AgentMessageDelivery.State = .queued,
                                        account: String = "local", human: Bool = true) async throws -> DraftFixture {
        let root = Self.temporaryRoot("draft")
        let setup = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let sender = try #require(await setup.createAgent(name: "Sender", summary: "", instructions: "", providerID: "draft-test", modelID: "vision"))
        let recipient = try #require(await setup.createAgent(name: "Recipient", summary: "", instructions: "", providerID: "draft-test", modelID: "vision"))
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 24,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<24 { for x in 0..<24 { bitmap.setColor(.systemBlue, atX: x, y: y) } }
        let bytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let file = root.appending(path: "review.png"); try bytes.write(to: file)
        let image = try #require(await setup.importAgentMessageImages([file]).first)
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let contexts = try AgentConversationStore(url: root.appending(path: "agent-conversations.json"))
        let scope = try await contexts.mailboxScope(accountID: account, senderID: sender.id, recipientID: recipient.id)
        let messenger = try AgentMessenger(service: agents, storeURL: root.appending(path: "agent-messages.json"))
        let input = AgentMessage(senderID: sender.id, recipientID: recipient.id, text: "Review this image",
            priority: .priority, createdAt: Date(timeIntervalSince1970: 1_700_000_000.125),
            delivery: .init(chainID: UUID(), originConversationID: scope), images: [image])
        if human { try await messenger.sendUserMessage(input, accountID: account, lifetime: .init()) }
        else { try await messenger.send(input) }
        if state != .queued {
            try await messenger.updateDelivery(id: input.id, state: .running)
            _ = try await messenger.publish(.init(groupID: scope, senderID: recipient.id,
                text: "Already saved result", createdAt: Date(timeIntervalSince1970: 1_700_000_001.125)),
                replyingTo: input.id, lifetime: .init())
            if state != .running { try await messenger.updateDelivery(id: input.id, state: state) }
        }
        let message = try #require(await messenger.allMessages().first)
        return .init(root: root, sender: sender, recipient: recipient, message: message, image: image, bytes: bytes)
    }

    @Test(arguments: [AgentMessageDelivery.State.queued, .running, .failed, .cancelled])
    @MainActor func restartThenReviewAndResendCreatesANewDeliveryAndPreservesPriorResults(state: AgentMessageDelivery.State) async throws {
        let f = try await draftFixture(state: state); defer { try? FileManager.default.removeItem(at: f.root) }
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), probe = DraftMessageProbe()
        await model.registry.register(DraftMessageProvider(probe: probe))
        await model.reloadWorkspaceData()
        let original = try #require(model.agentMessages.first { $0.id == f.message.id })
        #expect(original.delivery?.state == (state == .failed ? .failed : .cancelled))
        let files = ["agents.json", "agent-messages.json", "agent-conversations.json"].map { f.root.appending(path: $0) }
        let before = try files.map { try Data(contentsOf: $0) }
        let draft = try #require(await model.agentMessageForNewDraft(id: original.id))
        expectNoDifference(draft.message, original)
        #expect(model.canUseAgentMessageDraft(draft))
        expectNoDifference(try files.map { try Data(contentsOf: $0) }, before)
        #expect(model.runningAgentMessageScopes.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
        let requestsBeforeSend = await probe.requests.count
        expectNoDifference(requestsBeforeSend, 0)

        await model.cancelAutoReviewApprovals(nextAccountID: "other")
        model.settings.accountScope = "other"
        #expect(!model.canUseAgentMessageDraft(draft))
        #expect(await model.agentMessageForNewDraft(id: original.id) == nil)
        await model.cancelAutoReviewApprovals(nextAccountID: "local")
        model.settings.accountScope = nil
        await model.reloadAgentMessages()
        #expect(!model.canUseAgentMessageDraft(draft))
        let fresh = try #require(await model.agentMessageForNewDraft(id: original.id))
        #expect(model.canUseAgentMessageDraft(fresh))
        #expect(await model.sendAgentMessage(senderID: fresh.message.senderID, recipientID: fresh.message.recipientID,
            text: fresh.message.text, priority: fresh.message.priority, images: fresh.message.images ?? []))
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !model.runningAgentMessageScopes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.runningAgentMessageScopes.isEmpty)
        await model.reloadAgentMessages()
        let sent = try #require(model.agentMessages.first { $0.id != original.id })
        #expect(sent.id != original.id && sent.delivery?.chainID != original.delivery?.chainID)
        #expect(sent.delivery?.state == .completed)
        expectNoDifference(sent.text, original.text); expectNoDifference(sent.images, original.images)
        expectNoDifference(sent.senderID, original.senderID); expectNoDifference(sent.recipientID, original.recipientID)
        expectNoDifference(sent.priority, original.priority)
        expectNoDifference(model.agentMessages.first { $0.id == original.id }, original)
        let requests = await probe.requests
        try #require(requests.count == 1)
        expectNoDifference(requests[0].attachmentsByMessageID.values.flatMap { $0 }.map(\.data), [f.bytes])
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        expectNoDifference(reopened.agentMessages.first { $0.id == original.id }, original)
        #expect(reopened.agentMessages.count == 2 && reopened.runningAgentMessageScopes.isEmpty)
        #expect(reopened.agentMessages.first { $0.id == sent.id }?.delivery?.state == .completed)
        let requestsAfterReopen = await probe.requests.count
        expectNoDifference(requestsAfterReopen, 1)
    }

    @Test(arguments: ["foreign-account", "archived-sender", "archived-recipient", "retired-origin", "peer", "completed"])
    @MainActor func newDraftRequiresCurrentManualMailboxAndAvailableParticipants(mode: String) async throws {
        let f = try await draftFixture(state: mode == "completed" ? .completed : .failed,
            account: mode == "foreign-account" ? "other" : "local", human: mode != "peer")
        defer { try? FileManager.default.removeItem(at: f.root) }
        let agents = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode.hasPrefix("archived-") { try await agents.archive(id: mode == "archived-sender" ? f.sender.id : f.recipient.id) }
        if mode == "retired-origin" {
            let contexts = try AgentConversationStore(url: f.root.appending(path: "agent-conversations.json"))
            try await contexts.retireProjection(conversationID: try #require(f.message.delivery?.originConversationID))
        }
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await model.reloadWorkspaceData()
        let file = f.root.appending(path: "agent-messages.json"), bytes = try Data(contentsOf: file)
        #expect(await model.agentMessageForNewDraft(id: f.message.id) == nil)
        expectNoDifference(try Data(contentsOf: file), bytes)
        #expect(model.runningAgentMessageScopes.isEmpty && model.pendingAutoReviewApprovals.isEmpty)
    }

    @Test @MainActor func restoredDraftStillUsesNormalImageIntegrityChecksBeforeEnqueue() async throws {
        let f = try await draftFixture(state: .failed); defer { try? FileManager.default.removeItem(at: f.root) }
        let model = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false), probe = DraftMessageProbe()
        await model.registry.register(DraftMessageProvider(probe: probe))
        await model.reloadWorkspaceData()
        let draft = try #require(await model.agentMessageForNewDraft(id: f.message.id))
        let file = f.root.appending(path: "agent-message-images/\(f.image.id.prefix(2))/\(f.image.id)")
        try Data(repeating: 0, count: Int(f.image.byteCount)).write(to: file)
        #expect(!(await model.sendAgentMessage(senderID: draft.message.senderID, recipientID: draft.message.recipientID,
            text: draft.message.text, priority: draft.message.priority, images: draft.message.images ?? [])))
        #expect(model.runningAgentMessageScopes.isEmpty)
        await model.reloadAgentMessages()
        expectNoDifference(model.agentMessages, [draft.message])
        let requests = await probe.requests.count
        expectNoDifference(requests, 0)
    }

    @Test @MainActor func sendReadAndRestartProjectDurableMailboxes() async throws {
        let root = Self.temporaryRoot("durability")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await first.createAgent(name: "Planner", summary: "", instructions: "", providerID: "fake", modelID: "fake-stream")
        await first.createAgent(name: "Builder", summary: "", instructions: "", providerID: "fake", modelID: "fake-stream")
        let planner = try #require(first.agents.first(where: { $0.name == "Planner" }))
        let builder = try #require(first.agents.first(where: { $0.name == "Builder" }))

        let sent = await first.sendAgentMessage(
            senderID: planner.id,
            recipientID: builder.id,
            text: "  Please implement the parser.  ",
            priority: AgentMessagePriority.priority
        )

        #expect(sent)
        for _ in 0..<400 where !first.runningAgentMessageScopes.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(first.runningAgentMessageScopes.isEmpty)
        #expect(first.agentInbox(for: builder.id).map { $0.text } == ["Please implement the parser."])
        #expect(first.agentOutbox(for: planner.id).count == 1)
        #expect(first.agentThread(between: planner.id, and: builder.id).count == 1)
        #expect(first.agentMessageUnreadCounts[builder.id] == 1)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "agent-messages.json").path))

        await first.markAgentMessagesRead(recipientID: builder.id)
        #expect(first.agentMessageUnreadCounts[builder.id] == nil)
        #expect(first.agentInbox(for: builder.id).first?.deliveredAt != nil)

        let restarted = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await restarted.reloadWorkspaceData()
        #expect(restarted.agentThread(between: planner.id, and: builder.id).map { $0.text } == ["Please implement the parser."])
        #expect(restarted.agentInbox(for: builder.id).first?.deliveredAt != nil)
        #expect(restarted.agentMessageUnreadCounts[builder.id] == nil)
    }

    @Test @MainActor func invalidOrArchivedParticipantsNeverAppendToAnotherMailbox() async throws {
        let root = Self.temporaryRoot("validation")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.createAgent(name: "Sender", summary: "", instructions: "", providerID: "fake", modelID: "fake-stream")
        await model.createAgent(name: "Recipient", summary: "", instructions: "", providerID: "fake", modelID: "fake-stream")
        let sender = try #require(model.agents.first(where: { $0.name == "Sender" }))
        let recipient = try #require(model.agents.first(where: { $0.name == "Recipient" }))

        #expect(!(await model.sendAgentMessage(senderID: sender.id, recipientID: sender.id, text: "self")))
        #expect(!(await model.sendAgentMessage(senderID: sender.id, recipientID: UUID(), text: "unknown")))
        #expect(!(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: String(repeating: "x", count: 8_001))))
        await model.archiveAgent(id: recipient.id)
        #expect(!(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "archived recipient")))
        await model.restoreAgent(id: recipient.id)
        await model.archiveAgent(id: sender.id)
        #expect(!(await model.sendAgentMessage(senderID: sender.id, recipientID: recipient.id, text: "archived sender")))

        #expect(model.agentMessages.isEmpty)
        #expect(model.agentInbox(for: recipient.id).isEmpty)
        #expect(model.agentOutbox(for: sender.id).isEmpty)
    }

    private static func temporaryRoot(_ suffix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "filicon-agent-messaging-\(suffix)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }
}
