import AppKit
import SwiftUI
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconProviderKit
@testable import Filicon

private actor GroupImageGate {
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

private final class GroupImageQuotaGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var armed = false, waiting = false, released = false
    func arm() { condition.lock(); armed = true; condition.unlock() }
    var entered: Bool { condition.lock(); defer { condition.unlock() }; return waiting }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func inject(_ point: StorageQuotaFaultPoint) {
        guard point == .afterReservationPersist else { return }
        condition.lock(); defer { condition.unlock() }
        guard armed else { return }
        armed = false; waiting = true; condition.broadcast()
        while !released { condition.wait() }
    }
}

private actor GroupImageProbe {
    private(set) var requests: [InferenceRequest] = []
    func record(_ request: InferenceRequest) { requests.append(request) }
}

private struct GroupImageProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "group-image-fixture", displayName: "Group images", requiresAPIKey: false, supportsToolCalling: false)
    var gate: GroupImageGate?
    let probe: GroupImageProbe
    func models() async throws -> [AIModel] {
        await gate?.wait()
        return [.init(id: "vision", capabilities: .init(inputModalities: [.text, .image])), .init(id: "text")]
    }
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

@Suite("Group image composer and delivery", .timeLimit(.minutes(1)))
@MainActor struct GroupImageAppTests {
    private struct Fixture {
        let root: URL
        let model: AppModel
        let group: AgentGroup
        let engineer: AgentProfile
        let designer: AgentProfile
        let images: [AttachmentMetadata]
        let bytes: Data
        let probe: GroupImageProbe
    }
    private func fixture(textOnlyDesigner: Bool = false, gate: GroupImageGate? = nil, gif: Bool = false, webP: Bool = false,
                         quotaGate: GroupImageQuotaGate? = nil) async throws -> Fixture {
        let root = TestScratch.directory.appending(path: "filicon-group-image-\(UUID())")
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                             quotaFaultInjector: { quotaGate?.inject($0) })
        let engineer = try #require(await model.createAgent(name: "Engineer", summary: "", instructions: "", providerID: "group-image-fixture", modelID: "vision"))
        let designer = try #require(await model.createAgent(name: "Designer", summary: "", instructions: "", providerID: "group-image-fixture", modelID: textOnlyDesigner ? "text" : "vision"))
        #expect(await model.createGroup(name: "Image review", summary: "", memberIDs: [engineer.id, designer.id]))
        let group = try #require(model.groups.first)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 12,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let blue = NSColor(deviceRed: 0.2, green: 0.45, blue: 0.85, alpha: 1)
        let yellow = NSColor(deviceRed: 0.95, green: 0.78, blue: 0.3, alpha: 1)
        for y in 0..<12 { for x in 0..<24 { bitmap.setColor(x < 12 ? blue : yellow, atX: x, y: y) } }
        let bytes = webP ? StaticWebPFixture.stripes : try #require(bitmap.representation(using: gif ? .gif : .png, properties: [:]))
        let file = root.appending(path: webP ? "layout.webp" : gif ? "layout.gif" : "layout.png")
        try bytes.write(to: file)
        let images = try await model.importAgentMessageImages([file])
        let probe = GroupImageProbe()
        await model.registry.register(GroupImageProvider(gate: gate, probe: probe))
        return .init(root: root, model: model, group: group, engineer: engineer, designer: designer, images: images, bytes: bytes, probe: probe)
    }

    @Test(arguments: ["", "Review this layout", "@Engineer review", "@everyone review"], ["png", "gif", "webp"])
    func sendsActualBytesToRequestedMembersAndPersists(text: String, format: String) async throws {
        let f = try await fixture(gif: format == "gif", webP: format == "webp"); defer { try? FileManager.default.removeItem(at: f.root) }
        var posted = 0
        await f.model.sendGroupMessage(groupID: f.group.id, text: text, images: f.images) { posted += 1 }
        expectNoDifference(posted, 1)
        let user = try #require(f.model.groupMessages[f.group.id]?.first)
        expectNoDifference(user.images, f.images)
        expectNoDifference(user.text, text)
        let requests = await f.probe.requests
        expectNoDifference(requests.count, text.hasPrefix("@Engineer") ? 1 : 2)
        for request in requests {
            expectNoDifference(request.messages.last?.id, user.id)
            expectNoDifference(request.messages.last?.attachments, f.images)
            expectNoDifference(request.attachmentsByMessageID.keys.sorted(), [user.id])
            expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.data), [f.bytes])
            expectNoDifference(request.attachmentsByMessageID[user.id]?.map(\.metadata), f.images)
        }
        if text.hasPrefix("@Engineer") { #expect(requests.allSatisfy { $0.messages[0].text.contains(f.engineer.id.uuidString) }) }
        let restored = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        await restored.reloadWorkspaceData()
        expectNoDifference(restored.groupMessages[f.group.id]?.first?.images?.map(\.id), f.images.map(\.id))
        let restoredBytes = try await restored.agentMessageImageData(f.images[0])
        expectNoDifference(restoredBytes, f.bytes)
        #expect(f.model.runningGroups.isEmpty)
    }

    @Test func followupDoesNotReloadHistoricalImages() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Engineer review", images: f.images)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Designer summarize")
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 2)
        try #require(requests.count == 2)
        #expect(requests[1].attachmentsByMessageID.isEmpty)
        #expect(requests[1].messages.allSatisfy { $0.attachments.isEmpty })
        #expect(requests[1].messages.contains { $0.text.contains("\"omittedImageCount\":1") })
    }

    @Test func unsupportedMemberFailsBeforePostingButUnaddressedMemberDoesNotBlock() async throws {
        let f = try await fixture(textOnlyDesigner: true); defer { try? FileManager.default.removeItem(at: f.root) }
        var posted = false
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: f.images) { posted = true }
        #expect(!posted)
        #expect(f.model.errorMessage?.contains(f.designer.name) == true)
        expectNoDifference(f.model.groupMessages[f.group.id] ?? [], [])
        let rejectedCount = await f.probe.requests.count
        expectNoDifference(rejectedCount, 0)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Engineer review", images: f.images) { posted = true }
        #expect(posted)
        let acceptedCount = await f.probe.requests.count
        expectNoDifference(acceptedCount, 1)
    }

    @Test(arguments: ["unknown", "duplicate", "missing", "corrupt", "long"])
    func invalidInputPreservesDraftAndDoesNotPost(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let image = f.images[0]
        let blob = f.root.appending(path: "agent-message-images/\(image.id.prefix(2))/\(image.id)")
        if mode == "missing" { try FileManager.default.removeItem(at: blob) }
        if mode == "corrupt" { try Data(repeating: 0, count: Int(image.byteCount)).write(to: blob) }
        var draft = "Review"
        let text = mode == "long" ? String(repeating: "x", count: 8_000) + " @Engineer" : mode == "unknown" ? "@Stranger review" : draft
        await f.model.sendGroupMessage(groupID: f.group.id, text: text,
            images: mode == "duplicate" ? f.images + f.images : f.images) { draft = "" }
        expectNoDifference(draft, "Review")
        expectNoDifference(f.model.groupMessages[f.group.id] ?? [], [])
        let count = await f.probe.requests.count
        expectNoDifference(count, 0)
        #expect(f.model.errorMessage != nil)
        #expect(f.model.runningGroups.isEmpty)
    }

    @Test(arguments: ["invalid", "missing", "symlink"])
    func invalidImageSelectionDoesNotInstallEarlierImages(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        let bytes = StaticWebPFixture.stripes
        let first = f.root.appending(path: "new-selection.webp")
        try bytes.write(to: first)
        let later = f.root.appending(path: "invalid-selection.png")
        if mode == "invalid" { try Data("not an image".utf8).write(to: later) }
        if mode == "symlink" { try FileManager.default.createSymbolicLink(at: later, withDestinationURL: first) }
        let candidate = try PreparedAgentPublicationFile(bytes: bytes, filename: first.lastPathComponent)
        await #expect(throws: (any Error).self) { _ = try await f.model.importAgentMessageImages([first, later]) }
        #expect(try await store.storageInventory().active == before)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
        #expect(try await ledger.currentRecord(scope: "agent-image-blob", key: candidate.digest) == nil)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)
    }

    @Test func oversizedImageSelectionDoesNotInstallPartialBatch() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        var urls: [URL] = [], total = 0
        for index in 0..<4 {
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1_024, pixelsHigh: 1_024,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            let pixels = try #require(bitmap.bitmapData)
            var random = UInt32(index + 1)
            for offset in stride(from: 0, to: bitmap.bytesPerRow * bitmap.pixelsHigh, by: 4) {
                random ^= random << 13; random ^= random >> 17; random ^= random << 5
                pixels[offset] = UInt8(truncatingIfNeeded: random)
                pixels[offset + 1] = UInt8(truncatingIfNeeded: random >> 8)
                pixels[offset + 2] = UInt8(truncatingIfNeeded: random >> 16)
                pixels[offset + 3] = 255
            }
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            #expect(data.count <= AgentImageStore.maximumBytes)
            total += data.count
            let url = f.root.appending(path: "large-selection-\(index).png")
            try data.write(to: url); urls.append(url)
        }
        try #require(total > AgentImageStore.maximumGalleryBytes)
        await #expect(throws: AgentImageError.limit) { _ = try await f.model.importAgentMessageImages(urls) }
        #expect(try await store.storageInventory().active == before)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)
    }

    @Test func imageSelectionExceedingQuotaDoesNotInstallPartialBatch() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        let firstBytes = StaticWebPFixture.stripes
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let secondBytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let first = f.root.appending(path: "quota-first.webp"), second = f.root.appending(path: "quota-second.png")
        try firstBytes.write(to: first); try secondBytes.write(to: second)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
        let targetUsage = Int64(256 * 1_024 * 1_024 - firstBytes.count - secondBytes.count + 1)
        var remaining = targetUsage - (try await ledger.currentUsage().committedBytes)
        var index = 0
        while remaining > 0 {
            let size = min(remaining, Int64(8 * 1_024 * 1_024))
            let reservation = try await ledger.reserve(.init(scope: "fixture", key: "filled-\(index)", byteCount: size, generation: 1))
            _ = try await ledger.commit(reservation.id)
            remaining -= size; index += 1
        }
        let beforeUsage = try await ledger.currentUsage()
        await #expect(throws: StorageQuotaError.self) { _ = try await f.model.importAgentMessageImages([first, second]) }
        #expect(try await store.storageInventory().active == before)
        let afterUsage = try await ledger.currentUsage()
        #expect(afterUsage.committedBytes == beforeUsage.committedBytes)
        #expect(afterUsage.reservationCount == 0)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)
    }

    @Test func duplicateSelectedImagesKeepFirstNameAndOneQuotaRecord() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let first = f.root.appending(path: "first-name.webp"), second = f.root.appending(path: "second-name.webp")
        try StaticWebPFixture.stripes.write(to: first); try StaticWebPFixture.stripes.write(to: second)
        let images = try await f.model.importAgentMessageImages([first, second])
        #expect(images.count == 1 && images.first?.filename == "first-name.webp")
        let image = try #require(images.first)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        let ledger = try StorageQuotaLedger.live(dataRoot: f.root)
        let record = try #require(try await ledger.currentRecord(scope: "agent-image-blob", key: image.id))
        #expect(record.byteCount == StaticWebPFixture.stripes.count && record.generation == 1)
    }

    @Test func removingImageDraftDoesNotWriteOrDeleteSharedImages() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        let source = f.root.appending(path: "temporary-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        let image = try #require(selection.images.first)
        #expect(try await store.storageInventory().active == before)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        #expect(try await f.model.agentMessageImageInlinePreview(image).original == image)
        await f.model.discardAgentMessageImageDraft(selection.id)
        await #expect(throws: (any Error).self) { _ = try await f.model.agentMessageImageData(image) }
        #expect(try await store.storageInventory().active == before)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)

        let shared = f.root.appending(path: "same-as-saved.png")
        try f.bytes.write(to: shared)
        let duplicate = try await f.model.prepareAgentMessageImageDraft([shared], owner: owner)
        await f.model.discardAgentMessageImageDraft(duplicate.id)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)
        #expect(try await store.storageInventory().active == before)
    }

    @Test(arguments: ["group", "mailbox"])
    func sendingImageDraftPromotesBytesAndSurvivesReopen(route: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        let source = f.root.appending(path: "send-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        #expect(try await store.storageInventory().active == before)
        let image = try #require(selection.images.first)
        // Sending must use the original captured bytes, not reopen the path.
        try Data("changed after selection".utf8).write(to: source)
        if route == "group" {
            var posted = false
            await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                           imageDraftID: selection.id) { posted = true }
            #expect(posted)
            #expect(f.model.groupMessages[f.group.id]?.first?.images == selection.images)
        } else {
            #expect(await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
                text: "Review", images: selection.images, imageDraftID: selection.id))
            for _ in 0..<500 where !f.model.runningAgentMessageScopes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(f.model.runningAgentMessageScopes.isEmpty)
            await f.model.reloadAgentMessages()
            #expect(f.model.agentMessages.first?.images == selection.images)
        }
        await f.model.discardAgentMessageImageDraft(selection.id)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        #expect(try await reopened.agentMessageImageData(image) == StaticWebPFixture.stripes)
        let requests = await f.probe.requests
        #expect(requests.contains { $0.attachmentsByMessageID.values.flatMap { $0 }.contains { $0.data == StaticWebPFixture.stripes } })
    }

    @Test func failedGroupImagePreflightKeepsDraftWithoutInstallingBytes() async throws {
        let f = try await fixture(textOnlyDesigner: true); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "unsupported-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        var posted = false
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                       imageDraftID: selection.id) { posted = true }
        #expect(!posted)
        #expect(try await store.storageInventory().active == before)
        #expect(try await f.model.agentMessageImageData(try #require(selection.images.first)) == StaticWebPFixture.stripes)
        await f.model.sendGroupMessage(groupID: f.group.id, text: "@Engineer Review", images: selection.images,
                                       imageDraftID: selection.id) { posted = true }
        #expect(posted)
        await f.model.discardAgentMessageImageDraft(selection.id)
    }

    @Test func separateDraftsSharingBytesCanBeRemovedIndependently() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let firstOwner = AgentImageDraftOwner(), secondOwner = AgentImageDraftOwner()
        let source = f.root.appending(path: "shared-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let first = try await f.model.prepareAgentMessageImageDraft([source], owner: firstOwner)
        let second = try await f.model.prepareAgentMessageImageDraft([source], owner: secondOwner)
        let image = try #require(second.images.first)
        await f.model.discardAgentMessageImageDraft(first.id)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        await f.model.discardAgentMessageImageDraft(second.id)
        await #expect(throws: (any Error).self) { _ = try await f.model.agentMessageImageData(image) }
    }

    @Test(arguments: ["group", "mailbox"])
    func imageDraftSurvivesQuotaFailureAndCanBeRetried(route: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "quota-retry.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        let image = try #require(selection.images.first)
        let store = AgentImageStore(rootURL: f.root.appending(path: "agent-message-images"))
        let before = try await store.storageInventory().active
        let ledgerFile = f.root.appending(path: "quota/storage-quota-v1.json")
        let originalLedger = try Data(contentsOf: ledgerFile)
        try Data("invalid ledger".utf8).write(to: ledgerFile)
        var posted = false
        if route == "group" {
            await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                           imageDraftID: selection.id) { posted = true }
        } else {
            posted = await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
                text: "Review", images: selection.images, imageDraftID: selection.id)
        }
        #expect(!posted)
        #expect(try await store.storageInventory().active == before)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        try originalLedger.write(to: ledgerFile)
        if route == "group" {
            await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                           imageDraftID: selection.id) { posted = true }
        } else {
            posted = await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
                text: "Review", images: selection.images, imageDraftID: selection.id)
            for _ in 0..<500 where !f.model.runningAgentMessageScopes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(posted)
        await f.model.discardAgentMessageImageDraft(selection.id)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
    }

    @Test func pinnedImageDraftSurvivesRemovalUntilSendFinishes() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "pinned-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        let image = try #require(selection.images.first)
        #expect(f.model.retainAgentMessageImageDraft(selection.id, owner: owner))
        #expect(f.model.retainAgentMessageImageDraft(selection.id, owner: owner))
        await f.model.discardAgentMessageImageDraft(selection.id)
        #expect(!f.model.retainAgentMessageImageDraft(selection.id, owner: owner))
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        await f.model.finishAgentMessageImageDraftUse(selection.id)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        await f.model.finishAgentMessageImageDraftUse(selection.id)
        await #expect(throws: (any Error).self) { _ = try await f.model.agentMessageImageData(image) }
    }

    @Test func removingPinnedImageWhileSendWaitsDoesNotInterruptItsSnapshot() async throws {
        let gate = GroupImageGate()
        let f = try await fixture(gate: gate); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "pinned-send.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        let image = try #require(selection.images.first)
        #expect(f.model.retainAgentMessageImageDraft(selection.id, owner: owner))
        let send = Task { await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                                          imageDraftID: selection.id) }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); Issue.record("Send did not reach model preflight"); return }
        await f.model.discardAgentMessageImageDraft(selection.id)
        #expect(try await f.model.agentMessageImageData(image) == StaticWebPFixture.stripes)
        await gate.release(); await send.value
        await f.model.finishAgentMessageImageDraftUse(selection.id)
        #expect(f.model.groupMessages[f.group.id]?.first?.images == selection.images)
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        #expect(try await reopened.agentMessageImageData(image) == StaticWebPFixture.stripes)
    }

    @Test func pinnedMailboxDraftSurvivesComposerOwnerDeallocation() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var owner: AgentImageDraftOwner? = .init()
        let source = f.root.appending(path: "owner-disappeared.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: try #require(owner))
        #expect(f.model.retainAgentMessageImageDraft(selection.id, owner: try #require(owner)))
        owner = nil
        await f.model.discardAgentMessageImageDraft(selection.id)
        #expect(await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
            text: "Review", images: selection.images, imageDraftID: selection.id))
        await f.model.finishAgentMessageImageDraftUse(selection.id)
        for _ in 0..<500 where !f.model.runningAgentMessageScopes.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let reopened = AppModel(applicationSupportRoot: f.root, bootstrapImmediately: false)
        #expect(try await reopened.agentMessageImageData(try #require(selection.images.first)) == StaticWebPFixture.stripes)
    }

    @Test(arguments: ["group", "mailbox"])
    func unknownImageDraftCannotFallBackToPersistedBytes(route: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        var posted = false
        if route == "group" {
            await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: f.images,
                                           imageDraftID: UUID()) { posted = true }
            #expect(f.model.groupMessages[f.group.id]?.isEmpty != false)
        } else {
            posted = await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
                text: "Review", images: f.images, imageDraftID: UUID())
            await f.model.reloadAgentMessages()
            #expect(f.model.agentMessages.isEmpty)
        }
        #expect(!posted)
        #expect(await f.probe.requests.isEmpty)
        #expect(try await f.model.agentMessageImageData(f.images[0]) == f.bytes)
    }

    @Test func imageDraftAccountChangeRevokesBytesAndSelection() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "account-draft.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        await f.model.cancelAutoReviewApprovals(nextAccountID: "other")
        f.model.settings.accountScope = "other"
        await #expect(throws: (any Error).self) {
            _ = try await f.model.agentMessageImageData(try #require(selection.images.first))
        }
        var posted = false
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
                                       imageDraftID: selection.id) { posted = true }
        #expect(!posted)
    }

    @Test(arguments: ["sender", "recipient"])
    func mailboxDraftCannotAdoptNewPersonaDuringPromotion(mode: String) async throws {
        let gate = GroupImageQuotaGate()
        let f = try await fixture(quotaGate: gate); defer { gate.release(); try? FileManager.default.removeItem(at: f.root) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "promotion-persona.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        gate.arm()
        let send = Task { await f.model.sendAgentMessage(senderID: f.engineer.id, recipientID: f.designer.id,
            text: "Review", images: selection.images, imageDraftID: selection.id) }
        for _ in 0..<500 where !gate.entered { try await Task.sleep(for: .milliseconds(10)) }
        guard gate.entered else { gate.release(); _ = await send.value; Issue.record("Promotion did not reach quota reservation"); return }
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let original = mode == "sender" ? f.engineer : f.designer
        var changed = original; changed.instructions = "Temporary external change"
        try await other.update(changed); try await other.update(original)
        #expect(!(await f.model.updateAgent(f.engineer))) // Adopt the newer durable snapshot.
        gate.release()
        #expect(!(await send.value))
        await f.model.reloadAgentMessages()
        #expect(f.model.agentMessages.isEmpty)
        #expect(await f.probe.requests.isEmpty)
        #expect(try await f.model.agentMessageImageData(try #require(selection.images.first)) == StaticWebPFixture.stripes)
    }

    @Test(arguments: ["persona", "public", "archived", "unrelated"])
    func groupDraftPreflightRetainsRecipientPersona(mode: String) async throws {
        let gate = GroupImageGate()
        let f = try await fixture(gate: gate); defer { try? FileManager.default.removeItem(at: f.root) }
        if mode == "archived" { await f.model.archiveAgent(id: f.engineer.id) }
        let owner = AgentImageDraftOwner()
        let source = f.root.appending(path: "group-preflight.webp")
        try StaticWebPFixture.stripes.write(to: source)
        let selection = try await f.model.prepareAgentMessageImageDraft([source], owner: owner)
        var posted = false
        let send = Task { await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: selection.images,
            imageDraftID: selection.id) { posted = true } }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); await send.value; Issue.record("Model preflight did not start"); return }
        if mode != "unrelated" {
            let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
            if mode == "archived" { try await other.restore(id: f.engineer.id) }
            else {
                var changed = f.engineer
                if mode == "public" { changed.name = "Temporary name" } else { changed.instructions = "Temporary external change" }
                try await other.update(changed); try await other.update(f.engineer)
            }
            #expect(!(await f.model.updateAgent(f.designer)))
        } else {
            #expect(await f.model.createAgent(name: "Unrelated", summary: "", instructions: "",
                providerID: "group-image-fixture", modelID: "vision") != nil)
        }
        await gate.release(); await send.value
        #expect(posted == (mode == "unrelated"))
        #expect((f.model.groupMessages[f.group.id] ?? []).isEmpty == (mode != "unrelated"))
        #expect(await f.probe.requests.isEmpty == (mode != "unrelated"))
    }

    @Test(arguments: ["persona", "unrelated"])
    func imagePreflightLeaseIsRecheckedAtProviderAdmission(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let agents = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let lease = try await agents.captureGroupRosterIdentity(memberIDs: f.group.memberIDs, expectedProfiles: [f.engineer, f.designer])
        let other = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        if mode == "unrelated" { _ = try await other.create(name: "Other") }
        else {
            var changed = f.engineer; changed.instructions = "Temporary external change"
            try await other.update(changed); try await other.update(f.engineer)
        }
        let user = RoomMessage(groupID: f.group.id, senderID: nil, text: "Review", images: f.images)
        let responder = GroupConversationResponder(groupID: f.group.id, registry: f.model.registry,
            coordinator: TurnCoordinator(registry: f.model.registry, toolCatalog: ToolCatalog()), userMessageID: user.id,
            userImages: [.init(metadata: f.images[0], data: f.bytes)], imageRecipientIDs: [f.engineer.id], imageAdmissionLease: lease)
        if mode == "unrelated" { _ = try await responder.respond(agent: f.engineer, history: [user]) }
        else { await #expect(throws: (any Error).self) { _ = try await responder.respond(agent: f.engineer, history: [user]) } }
        #expect(await f.probe.requests.count == (mode == "unrelated" ? 1 : 0))
    }

    @Test func abandonedImageDraftsReleaseBoundedMemoryAndRejectWrongScope() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let prepared = try PreparedAgentPublicationFile(bytes: f.bytes, filename: "fixture.png")
        let drafts = AgentImageDraftStore(maximumBytes: f.bytes.count)
        var firstOwner: AgentImageDraftOwner? = .init()
        await #expect(throws: AgentImageError.limit) {
            _ = try await drafts.create([], owner: try #require(firstOwner), accountID: "local", generation: 1)
        }
        #expect(await drafts.byteCount == 0)
        let first = try await drafts.create([prepared], owner: try #require(firstOwner), accountID: "local", generation: 1)
        let nextOwner = AgentImageDraftOwner()
        await #expect(throws: AgentImageDraftError.capacity) {
            _ = try await drafts.create([prepared], owner: nextOwner, accountID: "local", generation: 1)
        }
        await #expect(throws: AgentImageDraftError.unavailable) {
            _ = try await drafts.load(first.id, matching: first.images, accountID: "other", generation: 1)
        }
        await #expect(throws: AgentImageDraftError.unavailable) {
            _ = try await drafts.load(first.id, matching: [], accountID: "local", generation: 1)
        }
        await #expect(throws: AgentImageDraftError.unavailable) {
            _ = try await drafts.load(first.id, matching: first.images, accountID: "local", generation: 2)
        }
        firstOwner = nil
        for _ in 0..<100 where await drafts.byteCount != 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await drafts.byteCount == 0)
        let next = try await drafts.create([prepared], owner: nextOwner, accountID: "local", generation: 1)
        #expect(try await drafts.load(next.id, matching: next.images, accountID: "local", generation: 1).first?.data == f.bytes)
        await #expect(throws: AgentImageDraftError.unavailable) {
            _ = try await drafts.load(first.id, matching: first.images, accountID: "local", generation: 1)
        }
    }

    @Test func persistenceFailureRollsBackAndPreservesDraft() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let destination = f.root.appending(path: "groups.json")
        let backup = f.root.appending(path: "groups.backup")
        try FileManager.default.moveItem(at: destination, to: backup)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var posted = false
        await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: f.images) { posted = true }
        #expect(!posted)
        expectNoDifference(f.model.groupMessages[f.group.id] ?? [], [])
        let count = await f.probe.requests.count
        expectNoDifference(count, 0)
        #expect(f.model.errorMessage != nil)
    }

    @Test(arguments: ["stop", "account", "members"])
    func invalidationDuringModelPreflightDoesNotPost(mode: String) async throws {
        let gate = GroupImageGate()
        let f = try await fixture(gate: gate); defer { try? FileManager.default.removeItem(at: f.root) }
        var posted = false
        let send = Task { await f.model.sendGroupMessage(groupID: f.group.id, text: "Review", images: f.images) { posted = true } }
        for _ in 0..<1_000 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let entered = await gate.entered
        if entered {
            if mode == "stop" { await f.model.stopGroup(id: f.group.id) }
            if mode == "account" { await f.model.cancelAutoReviewApprovals(nextAccountID: "other-account") }
            if mode == "members" { await f.model.updateGroupMembers(groupID: f.group.id, memberIDs: [f.engineer.id]) }
        }
        await gate.release()
        await send.value
        #expect(entered)
        #expect(!posted)
        expectNoDifference(f.model.groupMessages[f.group.id] ?? [], [])
        let count = await f.probe.requests.count
        expectNoDifference(count, 0)
        #expect(f.model.runningGroups.isEmpty)
    }

    @Test func reusedResponderAndPeerWakeCannotReplayImages() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let registry = f.model.registry
        let coordinator = TurnCoordinator(registry: registry, toolCatalog: ToolCatalog())
        let user = RoomMessage(groupID: f.group.id, senderID: nil, text: "Review", images: f.images)
        let attachment = InferenceAttachment(metadata: f.images[0], data: f.bytes)
        let responder = GroupConversationResponder(groupID: f.group.id, registry: registry, coordinator: coordinator,
            userMessageID: UUID(), userImages: [attachment])
        await #expect(throws: AgentImageError.unavailable) { try await responder.respond(agent: f.engineer, history: [user]) }
        let wrongRecipient = GroupConversationResponder(groupID: f.group.id, registry: registry, coordinator: coordinator,
            userMessageID: user.id, userImages: [attachment], imageRecipientIDs: [f.designer.id])
        await #expect(throws: AgentImageError.unavailable) { try await wrongRecipient.respond(agent: f.engineer, history: [user]) }
        let count = await f.probe.requests.count
        expectNoDifference(count, 0)
        let peer = RoomMessage(groupID: f.group.id, senderID: f.designer.id, text: "Review the summary only")
        let delegated = GroupConversationResponder(groupID: f.group.id, registry: registry, coordinator: coordinator,
            delegatedMessage: peer, userMessageID: user.id, userImages: [attachment])
        _ = try await delegated.respond(agent: f.engineer, history: [user, peer])
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 1)
        #expect(requests[0].attachmentsByMessageID.isEmpty)
        #expect(requests[0].messages.allSatisfy { $0.attachments.isEmpty })
    }

    @Test func imageDraftsStayInTheirOwnGroup() {
        var drafts = GroupImageDrafts()
        let first = UUID(), second = UUID()
        let image = AttachmentMetadata(id: "fixture", filename: "layout.png", mimeType: "image/png", byteCount: 1, kind: .image)
        drafts[first] = [image]
        expectNoDifference(drafts[second], [])
        expectNoDifference(drafts[first], [image])
        drafts = GroupImageDrafts()
        expectNoDifference(drafts[first], [])
    }

    @Test func rememberedGroupContextDoesNotCarryImageHandlesIntoPeerWake() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let agents = try AgentService(storeURL: f.root.appending(path: "agents.json"))
        let messenger = try AgentMessenger(service: agents, storeURL: f.root.appending(path: "image-test-mailbox.json"))
        let session = AgentMessagingSession(originConversationID: f.group.id, agents: agents, messenger: messenger,
            registry: f.model.registry, coordinator: TurnCoordinator(registry: f.model.registry, toolCatalog: ToolCatalog()))
        await session.remember(agentID: f.designer.id, messages: [.init(role: .user, text: "Previous group request", attachments: f.images)], response: "Reviewed")
        try await session.enqueueUserMessage(senderID: f.engineer.id, recipientID: f.designer.id, text: "Review the text summary only")
        try await session.drain()
        try await session.close()
        let requests = await f.probe.requests
        expectNoDifference(requests.count, 1)
        try #require(requests.count == 1)
        #expect(requests[0].messages.contains { $0.text == "Previous group request" })
        #expect(requests[0].messages.allSatisfy { $0.attachments.isEmpty })
        #expect(requests[0].attachmentsByMessageID.isEmpty)
    }

    @Test func groupImageDisclosureRendersInSevenLanguages() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"].map { URL(fileURLWithPath: $0) }
        let preview = try #require(NSImage(data: f.bytes))
        let galleryImages = (0..<4).map { index in
            AttachmentMetadata(id: "gallery-\(index)", filename: "layout-\(index + 1).png", mimeType: "image/png",
                               byteCount: Int64(f.bytes.count), kind: .image, altText: "商品卡片 \(index + 1) — Product layout")
        }
        let title = "Images are saved in this group and sent to the responding members' configured models. @mentions limit this turn's recipients."
        for language in ["en", "zh-Hant", "zh-Hans", "fr", "es", "ja", "ko"] {
            try await withUIRenderTurn(language: language) {
                if language != "en" { #expect(FiliconLocalization.string(title) != title) }
                let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 20) {
                    AgentMessageImageGallery(images: f.images) { _, image in
                        AgentMessageImagePreviewContent(image: image, preview: preview, expanded: true)
                    }
                    GroupImageDraftPreview(onRemove: {}) {
                        AgentMessageImageGallery(images: galleryImages) { _, image in
                            AgentMessageImagePreviewContent(image: image, preview: preview, compact: true)
                        }
                    }
                }
                    .padding(16).frame(width: 380, height: 660).background(FiliconTheme.canvas)
                    .environmentObject(f.model).environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .light))
                host.appearance = NSAppearance(named: .aqua)
                host.frame = .init(x: 0, y: 0, width: 380, height: 660)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.height <= 660)
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                if let output {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: output.appending(path: "group-image-\(language).png"))
                    let snapshot = try AttachmentImageSnapshot.prepare(f.bytes, filename: (try #require(f.images.first)).filename)
                    let viewer = NSHostingView(rootView: AttachmentImageView(snapshot: snapshot)
                        .frame(width: 760, height: 560)
                        .environment(\.locale, Locale(identifier: language)))
                    viewer.frame = .init(x: 0, y: 0, width: 760, height: 560)
                    viewer.layoutSubtreeIfNeeded()
                    let viewerBitmap = try #require(viewer.bitmapImageRepForCachingDisplay(in: viewer.bounds))
                    viewer.cacheDisplay(in: viewer.bounds, to: viewerBitmap)
                    try #require(viewerBitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appending(path: "image-zoom-\(language).png"))
                }
            }
        }
    }
}
