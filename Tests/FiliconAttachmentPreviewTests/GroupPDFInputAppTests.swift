import Foundation
import CoreGraphics
import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
import FiliconPersistence
@testable import Filicon

private actor GroupPDFProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private actor GroupPDFGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false
    func wait() async {
        guard !released else { return }
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private struct GroupPDFProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "group-pdf-fixture", displayName: "PDF fixture", requiresAPIKey: false, supportsToolCalling: true)
    let probe: GroupPDFProbe
    var supportsDocuments = true
    var gate: GroupPDFGate?
    func models() async throws -> [AIModel] {
        await gate?.wait()
        return [.init(id: "test", capabilities: .init(inputModalities: supportsDocuments ? [.text, .image, .document] : [.text, .image]))]
    }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request)
                do {
                    let reminder = request.messages.contains { $0.text.contains("host-bound reminder for the same group turn") }
                    if request.toolExchanges.contains(where: { $0.calls.contains { $0.name == "SendMessage" } }) {
                        continuation.yield(.completed(.stop))
                    } else if reminder {
                        let call = try NormalizedToolCall(id: "pdf-response", name: "SendMessage",
                            argumentsJSON: JSONEncoder().encode(["text": "Reviewed document response"]))
                        continuation.yield(.toolCallStarted(id: call.id, name: call.name))
                        continuation.yield(.toolCallCompleted(call))
                        continuation.yield(.completed(.toolUse))
                    } else {
                        continuation.yield(.textDelta("PRIVATE DOCUMENT DRAFT"))
                        continuation.yield(.completed(.stop))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Group PDF input", .serialized, .timeLimit(.minutes(1)))
struct GroupPDFInputAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let group: AgentGroup
        let agent: AgentProfile
        let file: URL
        let bytes: Data
        let probe: GroupPDFProbe
    }

    private func fixture(supportsDocuments: Bool = true) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-pdf-input-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let agent = try #require(await model.createAgent(name: "Reader", summary: "", instructions: "", providerID: "group-pdf-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Document review", summary: "", memberIDs: [agent.id]))
        let group = try #require(model.groups.first)
        let output = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: output as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 72, height: 72)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil); context.endPDFPage(); context.closePDF()
        let bytes = output as Data
        let file = root.appending(path: "review.pdf")
        try bytes.write(to: file)
        let probe = GroupPDFProbe()
        await model.registry.register(GroupPDFProvider(probe: probe, supportsDocuments: supportsDocuments))
        return .init(root: root, model: model, group: group, agent: agent, file: file, bytes: bytes, probe: probe)
    }

    @Test(arguments: ["@Reader review this", ""])
    func userPDFReachesOnlyTheCurrentGroupTurnAndPersists(text: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        #expect(f.model.groupDocumentDrafts[f.group.id] == files)
        var posted = 0
        await f.model.sendGroupMessage(groupID: f.group.id, text: text, documents: files) { posted += 1 }
        #expect(posted == 1)
        #expect(f.model.groupDocumentDrafts[f.group.id] == nil)
        let rows = try #require(f.model.groupMessages[f.group.id])
        let user = try #require(rows.first { $0.senderID == nil })
        expectNoDifference(user.files, files)
        #expect(rows.contains { $0.senderID == f.agent.id && $0.text == "Reviewed document response" })
        #expect(!rows.contains { $0.text.contains("PRIVATE DOCUMENT DRAFT") || $0.text.contains("host-bound reminder") })
        let requests = await f.probe.requests
        #expect(requests.count == 3)
        #expect(requests.contains { $0.messages.contains { $0.text.contains("\"hasAttachments\":true") && $0.text.contains(user.id.uuidString) } })
        for request in requests {
            expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.data), [f.bytes])
            expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.metadata), files)
        }
        let reminder = try #require(requests.first { $0.messages.contains { $0.text.contains("host-bound reminder") } })
        expectNoDifference(reminder.tools.map(\.name), ["SendMessage"])
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let stored = try await lifecycle.data(for: try #require(files.first), owner: .init(conversationID: f.group.id, messageID: user.id))
        expectNoDifference(stored, f.bytes)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        let restored = try #require(reopened.groupMessages[f.group.id]?.first { $0.id == user.id }?.files?.first)
        #expect(restored.id == files[0].id && restored.filename == files[0].filename
            && restored.mimeType == files[0].mimeType && restored.byteCount == files[0].byteCount)
        #expect(abs(restored.createdAt.timeIntervalSince(files[0].createdAt)) < 0.001)
        let reopenedBytes = try await lifecycle.data(for: restored, owner: .init(conversationID: f.group.id, messageID: user.id))
        expectNoDifference(reopenedBytes, f.bytes)
        if text.isEmpty {
            let history = try #require(reopened.groupMessages[f.group.id])
            let response = try #require(history.first { $0.senderID == f.agent.id && $0.text == "Reviewed document response" })
            let address = try #require(user.shortAddress)
            let directory = GroupMessageReferenceDirectory(history: history, groupID: f.group.id)
            var revealed: UUID?
            let view = RichMarkdownView.transcript(source: "[Document](sand-msg:\(address))", messageReferences: .init(
                target: { directory.target(for: $0, from: response.id) }, show: { revealed = $0 }),
                openLink: { _ in Issue.record("Internal reference opened an external URL"); return false })
            #expect(view.open(try #require(URL(string: "sand-msg:\(address)"))))
            #expect(revealed == user.id)
        }
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Reader follow up")
        let later = try #require(await f.probe.requests.last)
        #expect(later.attachmentsByMessageID.isEmpty)
        #expect(later.messages.contains { $0.text.contains("omittedFileCount") })
    }

    @Test func threadPDFIsStoredAndForwardedWithTheSameGroupReply() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Reader propose a layout")
        let original = try #require(f.model.groupMessages[f.group.id]?.first { $0.senderID == nil })
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        var posted = false
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Reader review this", documents: files,
            replyToMessageID: original.id, branched: true) { posted = true }
        #expect(posted)
        let branch = try #require(f.model.groupMessages[f.group.id]?.last { $0.senderID == nil })
        #expect(branch.branched == true && branch.replyToMessageID == original.id && branch.files == files)
        let requests = await f.probe.requests
        #expect(requests.contains { $0.attachmentsByMessageID[branch.id]?.map(\.data) == [f.bytes] })
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        let restored = try #require(reopened.groupMessages[f.group.id]?.first { $0.id == branch.id })
        #expect(restored.branched == true && restored.replyToMessageID == original.id && restored.files?.map(\.id) == files.map(\.id))
    }

    @Test func unsupportedModelLeavesTheDocumentDraftAvailableForRetry() async throws {
        let f = try await fixture(supportsDocuments: false); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        var posted = 0
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) { posted += 1 }
        #expect(posted == 0)
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
        await f.model.registry.register(GroupPDFProvider(probe: f.probe))
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) { posted += 1 }
        #expect(posted == 1)
        #expect(f.model.groupMessages[f.group.id]?.first?.files == files)
    }

    @Test func failedGroupSaveKeepsDocumentDraftAndAllowsRetry() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        let destination = f.root.appending(path: "groups.json")
        let backup = f.root.appending(path: "groups.backup")
        try FileManager.default.moveItem(at: destination, to: backup)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var posted = 0
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) { posted += 1 }
        #expect(posted == 0)
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(f.model.groupDocumentDrafts[f.group.id] == files)
        #expect(await f.probe.requests.isEmpty)
        try FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: backup, to: destination)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) { posted += 1 }
        #expect(posted == 1)
        #expect(f.model.groupMessages[f.group.id]?.first?.files == files)
    }

    @Test func imageAndPDFCanBeSentTogetherWithoutChangingTheirBytes() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        for y in 0..<2 { for x in 0..<2 { bitmap.setColor(.blue, atX: x, y: y) } }
        let imageBytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let imageURL = f.root.appending(path: "image.png"); try imageBytes.write(to: imageURL)
        let images = try await f.model.importAgentMessageImages([imageURL])
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review both", images: images, documents: files)
        let user = try #require(f.model.groupMessages[f.group.id]?.first { $0.senderID == nil })
        expectNoDifference(user.images, images); expectNoDifference(user.files, files)
        let request = try #require(await f.probe.requests.first)
        expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.data), [imageBytes, f.bytes])
        expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.metadata), images + files)
    }

    @Test func anotherGroupCannotUseTheStagedDocument() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        #expect(await f.model.createGroup(name: "Other", summary: "", memberIDs: [f.agent.id]))
        let other = try #require(f.model.groups.first { $0.id != f.group.id })
        await f.model.sendGroupMessage(groupID: other.id, text: "Review", documents: files)
        #expect((f.model.groupMessages[other.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files)
        #expect(f.model.groupMessages[f.group.id]?.first?.files == files)
    }

    @Test func reusedResponderAndPeerWakeCannotReplayPDF() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        defer { f.model.discardGroupDocuments(groupID: f.group.id) }
        let file = try #require(files.first)
        let user = RoomMessage(groupID: f.group.id, senderID: nil, text: "Review", files: files)
        let input = InferenceAttachment(metadata: file, data: f.bytes)
        let coordinator = TurnCoordinator(registry: f.model.registry, toolCatalog: ToolCatalog())
        let stale = GroupConversationResponder(groupID: f.group.id, registry: f.model.registry, coordinator: coordinator,
            userMessageID: UUID(), userDocuments: [input], documentRecipientIDs: [f.agent.id])
        await #expect(throws: GroupDocumentError.unavailable) { try await stale.respond(agent: f.agent, history: [user]) }
        let wrongRecipient = GroupConversationResponder(groupID: f.group.id, registry: f.model.registry, coordinator: coordinator,
            userMessageID: user.id, userDocuments: [input], documentRecipientIDs: [UUID()])
        await #expect(throws: GroupDocumentError.unavailable) { try await wrongRecipient.respond(agent: f.agent, history: [user]) }
        #expect(await f.probe.requests.isEmpty)
        let peer = RoomMessage(groupID: f.group.id, senderID: UUID(), text: "Review the summary")
        let delegated = GroupConversationResponder(groupID: f.group.id, registry: f.model.registry, coordinator: coordinator,
            delegatedMessage: peer, userMessageID: user.id, userDocuments: [input], documentRecipientIDs: [f.agent.id])
        _ = try await delegated.respond(agent: f.agent, history: [user, peer])
        let request = try #require(await f.probe.requests.first)
        #expect(request.attachmentsByMessageID.isEmpty)
        #expect(request.messages.allSatisfy { $0.attachments.isEmpty })
    }

    @Test(arguments: ["remove", "account", "members"])
    func revokingDocumentDuringModelPreflightPreventsPosting(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        let gate = GroupPDFGate()
        await f.model.registry.register(GroupPDFProvider(probe: f.probe, gate: gate))
        let send = Task { await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.entered)
        switch mode {
        case "account": await f.model.cancelAutoReviewApprovals(nextAccountID: "other-account")
        case "members": await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: [])
        default: f.model.discardGroupDocuments(groupID: f.group.id)
        }
        await gate.release()
        await send.value
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
    }

    @Test func stoppingDuringDocumentPreflightKeepsDraftForRetry() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        let gate = GroupPDFGate()
        await f.model.registry.register(GroupPDFProvider(probe: f.probe, gate: gate))
        let send = Task { await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await gate.entered)
        await f.model.stopGroup(id: f.group.id)
        await gate.release()
        await send.value
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
        await f.model.registry.register(GroupPDFProvider(probe: f.probe))
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", documents: files)
        #expect(f.model.groupMessages[f.group.id]?.first?.files == files)
    }

    @Test func invalidFileIsRejectedWithoutPosting() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let invalid = f.root.appending(path: "invalid.pdf")
        try Data("not a PDF".utf8).write(to: invalid)
        await #expect(throws: GroupDocumentError.self) {
            try await f.model.importGroupDocuments([invalid], groupID: f.group.id)
        }
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        #expect(files.count == 1)
        f.model.discardGroupDocuments(groupID: f.group.id)
    }

    @Test func oversizedBatchDoesNotLeavePartialDocumentDraft() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let oversized = f.root.appending(path: "too-large.pdf")
        try Data(repeating: 0, count: 5 * 1_024 * 1_024 + 1).write(to: oversized)
        await #expect(throws: GroupDocumentError.limit) {
            try await f.model.importGroupDocuments([f.file, oversized], groupID: f.group.id)
        }
        #expect(f.model.groupDocumentDrafts[f.group.id] == nil)
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty)
        #expect(await f.probe.requests.isEmpty)
        let retry = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        #expect(retry.count == 1)
        f.model.discardGroupDocuments(groupID: f.group.id)
    }

    @Test(arguments: [false, true])
    func appStartupRecoversInterruptedDocumentInput(saved: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        let file = try #require(files.first)
        let owner = AttachmentReferenceOwner(conversationID: f.group.id, messageID: UUID())
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        _ = try await lifecycle.beginGroupDocumentInput(owner: owner, documents: files)
        try await lifecycle.addReference(file, owner: owner)
        if saved {
            let agents = try AgentService(storeURL: f.root.appending(path: "agents.json"))
            let groups = try GroupService(agents: agents, storeURL: f.root.appending(path: "groups.json"))
            _ = try await groups.postUserMessage("Saved", groupID: f.group.id, files: files, messageID: owner.messageID)
        }
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.bootstrap(); await reopened.setAutomationRuntimeActive(false)
        #expect(try await lifecycle.pendingGroupDocumentInputs().isEmpty)
        let references = try await index.references(owner: owner)
        #expect(references.map(\.blobID) == (saved ? [file.id] : []))
        if saved {
            let restored = try #require(reopened.groupMessages[f.group.id]?.first { $0.id == owner.messageID }?.files?.first)
            let restoredBytes = try await lifecycle.data(for: restored, owner: owner)
            expectNoDifference(restoredBytes, f.bytes)
        }
    }

    @Test func appStartupSkipsPendingInputWhileAnotherHostHoldsTheFence() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        let file = try #require(files.first)
        let owner = AttachmentReferenceOwner(conversationID: f.group.id, messageID: UUID())
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: f.root)
        let index = try AttachmentReferenceRepository(databaseURL: f.root.appending(path: "attachment-index.sqlite"))
        let fence = try GroupDocumentInputFence.acquire(root: f.root)
        _ = try await lifecycle.beginGroupDocumentInput(owner: owner, documents: files)
        try await lifecycle.addReference(file, owner: owner)
        let other = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await other.bootstrap(); await other.setAutomationRuntimeActive(false)
        #expect(try await lifecycle.pendingGroupDocumentInputs().count == 1)
        #expect(try await index.references(owner: owner).count == 1)
        fence.close()
        let restarted = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await restarted.bootstrap(); await restarted.setAutomationRuntimeActive(false)
        #expect(try await lifecycle.pendingGroupDocumentInputs().isEmpty)
        #expect(try await index.references(owner: owner).isEmpty)
    }

    @Test func documentComposerShowsSelectedFileAndAudienceNotice() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.model.bootstrap(); await f.model.setAutomationRuntimeActive(false)
        let files = try await f.model.importGroupDocuments([f.file], groupID: f.group.id)
        defer { f.model.discardGroupDocuments(groupID: f.group.id) }
        try await withUIRenderTurn(language: "zh-Hant") {
            let view = GroupConversationView(group: f.group, draft: .constant("請閱讀文件"), images: .constant([]),
                documents: .constant(files), replyTargetID: .constant(nil), threadFork: .constant(false)).environmentObject(f.model)
                .environment(\.locale, Locale(identifier: "zh-Hant")).environment(\.colorScheme, .light)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .aqua)
            host.frame = .init(x: 0, y: 0, width: 1_000, height: 820)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let directory = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try #require(bitmap.representation(using: .png, properties: [:]))
                    .write(to: directory.appending(path: "group-pdf-composer-zh-Hant.png"))
            }
        }
    }
}
