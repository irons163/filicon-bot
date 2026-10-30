import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconDomain
import FiliconAppServices
import FiliconProviderKit
@testable import Filicon

private actor ForkProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}
private struct ForkProvider: AIProvider {
    let probe: ForkProbe
    let descriptor = ProviderDescriptor(id: "fork-fixture", displayName: "Fork fixture", requiresAPIKey: false, supportsToolCalling: false)
    func models() async throws -> [AIModel] { [.init(id: "test")] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                await probe.record(request); continuation.yield(.textDelta("PASS"))
                continuation.yield(.completed(.stop)); continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

@MainActor @Suite("Group branch app workflow", .serialized, .timeLimit(.minutes(1)))
struct GroupConversationForkAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let source: AgentGroup
        let anchor: RoomMessage
        let members: [AgentProfile]
        let probe: ForkProbe
    }
    private func fixture(withImage: Bool = false) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-fork-app-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let one = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "PRIVATE_ENGINEER",
            providerID: "fork-fixture", modelID: "test"))
        let two = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "PRIVATE_DESIGNER",
            providerID: "fork-fixture", modelID: "test"))
        #expect(await model.createGroup(name: "Original", summary: "Public goal", memberIDs: [one.id, two.id]))
        let group = try #require(model.groups.first)
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let store = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let media = AttachmentMetadata(id: String(repeating: "a", count: 64), filename: "PRIVATE_IMAGE_NAME",
            mimeType: "image/png", byteCount: 1, kind: .image, createdAt: Date())
        let anchor = try await store.postUserMessage("COPIED_CONTEXT @everyone", groupID: group.id, images: withImage ? [media] : [])
        _ = try await store.postUserMessage("LATER_NOT_COPIED", groupID: group.id)
        // Reopen after fixture seeding so the App uses the actual durable actor state.
        let reopened = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        let probe = ForkProbe(); await reopened.registry.register(ForkProvider(probe: probe))
        return .init(root: root, model: reopened, source: group, anchor: anchor, members: [one, two], probe: probe)
    }
    @Test func reviewedBranchIsIdleDurableIndependentAndOnlyNewInputSelectsResponders() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let original = f.model.groupMessages[f.source.id, default: []]
        let bytes = try Data(contentsOf: f.root.appending(path: "groups.json"))
        let review = try #require(await f.model.reviewGroupFork(groupID: f.source.id, messageID: f.anchor.id))
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "groups.json")), bytes)
        let branch = try #require(await f.model.createGroupFork(review, name: "Independent branch"))
        #expect(branch.id != f.source.id && branch.forkContext?.entries.map(\.text) == [f.anchor.text])
        #expect(f.model.groupMessages[branch.id, default: []].isEmpty && f.model.runningGroups.isEmpty)
        expectNoDifference(f.model.groupMessages[f.source.id, default: []], original)
        let beforeSend = await f.probe.requests
        expectNoDifference(beforeSend.count, 0)
        #expect(await f.model.createGroupFork(review, name: "Duplicate") == nil)
        await f.model.sendGroupMessage(groupID: branch.id, text: "@Engineer continue with the copied context")
        let requests = await f.probe.requests
        try #require(requests.count == 1)
        #expect(requests[0].messages.first?.text.contains(f.members[0].id.uuidString) == true)
        #expect(requests[0].messages.last?.text == "@Engineer continue with the copied context")
        #expect(requests[0].messages.contains { $0.text.contains("Reviewed context from an earlier discussion") && $0.text.contains("COPIED_CONTEXT") })
        let wire = String(reflecting: requests[0])
        #expect(!wire.contains("LATER_NOT_COPIED") && !wire.contains("PRIVATE_DESIGNER"))
        #expect(requests[0].attachmentsByMessageID.isEmpty)
        expectNoDifference(f.model.groupMessages[f.source.id, default: []], original)
        let restarted = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await restarted.reloadWorkspaceData()
        expectNoDifference(restarted.groups.first { $0.id == branch.id }?.forkContext, branch.forkContext)
        expectNoDifference(restarted.groupMessages[f.source.id, default: []], original)
        #expect(restarted.runningGroups.isEmpty && restarted.pendingAutoReviewApprovals.isEmpty)
        let followup = ForkProbe(); await restarted.registry.register(ForkProvider(probe: followup))
        await restarted.sendGroupMessage(groupID: branch.id, text: "@Designer review only the new branch")
        let later = await followup.requests
        try #require(later.count == 1)
        #expect(later[0].messages.contains { $0.text.contains("COPIED_CONTEXT") })
    }

    @Test func groupBranchShowsAndTransmitsMissingMediaWithoutItsBytesOrName() async throws {
        let f = try await fixture(withImage: true); defer { try? FileManager.default.removeItem(at: f.root) }
        let review = try #require(await f.model.reviewGroupFork(groupID: f.source.id, messageID: f.anchor.id))
        #expect(review.context.entries.first?.omittedMedia == true)
        let branch = try #require(await f.model.createGroupFork(review, name: "Text branch"))
        await f.model.sendGroupMessage(groupID: branch.id, text: "@Engineer continue")
        let request = try #require(await f.probe.requests.first)
        let context = try #require(request.messages.first { $0.text.contains("Reviewed context from an earlier discussion") })
        #expect(context.text.contains("\"omittedMedia\":true"))
        #expect(context.text.contains("original attachments are not available"))
        #expect(!String(reflecting: request).contains("PRIVATE_IMAGE_NAME"))
        #expect(request.attachmentsByMessageID.isEmpty)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await reopened.reloadWorkspaceData()
        #expect(reopened.groups.first { $0.id == branch.id }?.forkContext?.entries.first?.omittedMedia == true)
    }

    @Test(arguments: ["cancel", "account-aba", "membership-aba", "persona-aba", "archive", "busy"])
    func staleBranchPreviewNeverCreatesAGroupOrRunsWork(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let review = try #require(await f.model.reviewGroupFork(groupID: f.source.id, messageID: f.anchor.id))
        if mode == "cancel" { review.close() }
        if mode == "account-aba" {
            await f.model.cancelAutoReviewApprovals(nextAccountID: "other"); f.model.settings.accountScope = "other"
            await f.model.cancelAutoReviewApprovals(nextAccountID: "local"); f.model.settings.accountScope = nil
        }
        if mode == "membership-aba" {
            await f.model.updateGroupMembers(groupID: f.source.id, memberIDs: [f.members[0].id])
            await f.model.updateGroupMembers(groupID: f.source.id, memberIDs: f.source.memberIDs)
        }
        if mode == "persona-aba" {
            var changed = f.members[0]; changed.modelID = "changed"
            #expect(await f.model.updateAgent(changed)); #expect(await f.model.updateAgent(f.members[0]))
        }
        if mode == "archive" { await f.model.archiveAgent(id: f.members[0].id) }
        if mode == "busy" { f.model.runningGroups.insert(f.source.id) }
        let before = try Data(contentsOf: f.root.appending(path: "groups.json"))
        #expect(await f.model.createGroupFork(review, name: "No creation") == nil)
        if mode == "busy" { f.model.runningGroups.remove(f.source.id) }
        expectNoDifference(try Data(contentsOf: f.root.appending(path: "groups.json")), before)
        #expect(f.model.groups.count == 1)
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 0)
    }

    @Test(arguments: ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"])
    func branchContextRendersWithoutReusingOldInteractiveControls(language: String) async throws {
        let context = try GroupForkContext(sourceGroupName: "Original team",
            entries: [.init(sourceTitle: "", role: .user, text: "REVIEWED TASK", omittedMedia: true),
                      .init(sourceTitle: "Engineer", role: .assistant, text: "REVIEWED RESULT")], omittedMessageCount: 2)
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        for dark in [false, true] {
            try await withUIRenderTurn(language: language) {
                let host = NSHostingView(rootView: GroupForkContextView(context: context, expanded: true)
                    .padding(20).frame(width: 500).background(FiliconTheme.canvas)
                    .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light))
                host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                host.frame = .init(x: 0, y: 0, width: 500, height: 420); host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 420)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appending(path: "group-fork-\(language)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}
