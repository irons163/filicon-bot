import Foundation
import Testing
import CustomDump
import FiliconAppServices
import FiliconDomain
import FiliconPersistence
import FiliconProviderKit
@testable import Filicon

private final class ComposerImportHold: @unchecked Sendable {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var armed = false
    private var entered = false
    private var released = false
    let fails: Bool
    init(fails: Bool) { self.fails = fails }
    func arm() { lock.withLock { armed = true } }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; signal.signal() } } }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        lock.lock()
        guard armed, point == .afterUploadIndex else { lock.unlock(); return }
        armed = false; entered = true; lock.unlock()
        #expect(signal.wait(timeout: .now() + 10) == .success)
        if fails { throw CocoaError(.fileWriteUnknown) }
    }
}

private struct ComposerImportProvider: AIProvider {
    let descriptor = ProviderDescriptor(id: "composer-import", displayName: "Composer import", requiresAPIKey: false)
    func models() async throws -> [AIModel] { [.init(id: "test", capabilities: .init(inputModalities: [.text, .document]))] }
    func stream(_ request: InferenceRequest) -> AsyncThrowingStream<InferenceEvent, Error> {
        Issue.record("Importing composer files must not request inference")
        return AsyncThrowingStream { $0.finish() }
    }
}

private final class ComposerImportSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var next = 0
    let first: ComposerImportHold
    let second = ComposerImportHold(fails: false)
    init(firstFails: Bool) { first = ComposerImportHold(fails: firstFails); first.arm(); second.arm() }
    func inject(_ point: AttachmentLifecycleFaultPoint) throws {
        guard point == .afterUploadIndex else { return }
        let index = lock.withLock { let value = next; next += 1; return value }
        if index == 0 { try first.inject(point) }
        else if index == 1 { try second.inject(point) }
    }
}

@Suite("Composer attachment import account ownership", .serialized)
struct ComposerAttachmentImportTests {
    @Test(arguments: ["account", "root", "conversation", "cancel", "switch"])
    @MainActor func threadImportKeepsItsOriginalOwnerAcrossInvalidation(change: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-import-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let hold = ComposerImportHold(fails: false)
        defer { hold.release() }
        let model = AppModel(applicationSupportRoot: directory, bootstrapImmediately: false,
            attachmentFaultInjector: { try hold.inject($0) })
        await model.bootstrap(); await model.registry.register(ComposerImportProvider())
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        let root = ChatMessage(role: .user, text: "Original root")
        model.conversations[ci].messages.append(root)
        try await ConversationStore(fileURL: directory.appending(path: "conversations.json")).save(model.conversations)
        await model.loadDirectThreadDraft(conversationID: id, rootID: root.id, generation: model.directReferenceGeneration)
        await model.refreshModels()
        let file = directory.appending(path: "thread.txt")
        try Data("Thread-owned bytes".utf8).write(to: file)
        hold.arm()
        let operation = try #require(model.importDirectThreadAttachments([file], conversationID: id, rootID: root.id))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !hold.hasEntered && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        if change == "account" { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        else if change == "root" { model.deleteMessage(id: root.id) }
        else if change == "conversation" { model.deleteConversation(id: id) }
        else if change == "cancel" { operation.cancel() }
        else { model.selection = nil }
        hold.release(); await operation.value
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachment-index.sqlite"))
        if change == "switch" {
            #expect(model.directThreadAttachments[id]?[root.id]?.map(\.filename) == ["thread.txt"])
            #expect(try await references.uploads().count == 1)
            model.selection = id
            let metadata = try #require(model.directThreadAttachments[id]?[root.id]?.first)
            model.removeDirectThreadAttachment(id: metadata.id, conversationID: id, rootID: root.id)
            while try await !references.uploads().isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        } else {
            #expect(model.directThreadAttachments[id]?[root.id]?.isEmpty != false)
        }
        #expect(try await references.uploads().isEmpty)
        #expect(model.pendingAttachments.isEmpty)
        #expect(!model.isImportingAttachments)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func accountTransitionRejectsLateImportsAndPreservesNewComposer(returnToAccount: Bool, lateFailure: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-composer-import-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hold = ComposerImportHold(fails: lateFailure)
        defer { hold.release() }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try hold.inject($0) })
        await model.bootstrap()
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        await model.registry.register(ComposerImportProvider())
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        let original = model.conversations[ci]
        let oldFile = root.appending(path: "old-account.txt"), oldSecond = root.appending(path: "old-second.txt")
        let newFile = root.appending(path: "new-account.txt")
        try Data("Old account bytes".utf8).write(to: oldFile)
        try Data("Old second file bytes".utf8).write(to: oldSecond)
        let newBytes = Data("New account bytes".utf8)
        try newBytes.write(to: newFile)
        hold.arm()
        let oldImport = try #require(model.importAttachments([oldFile, oldSecond]))
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        await model.cancelAutoReviewApprovals(nextAccountID: "other")
        model.settings.accountScope = "other"
        if returnToAccount {
            await model.cancelAutoReviewApprovals(nextAccountID: "local")
            model.settings.accountScope = "local"
        }
        #expect(!model.isImportingAttachments)
        model.draft = "New account composer"
        model.errorMessage = "New account status"
        let newImport = try #require(model.importAttachments([newFile]))
        #expect(model.isImportingAttachments)
        hold.release()
        await oldImport.value; await newImport.value
        #expect(!model.isImportingAttachments)
        expectNoDifference(model.pendingAttachments.map(\.filename), [newFile.lastPathComponent])
        expectNoDifference(model.draft, "New account composer")
        expectNoDifference(model.errorMessage, "New account status")
        expectNoDifference(model.conversations[ci], original)
        let metadata = try #require(model.pendingAttachments.first(where: { $0.filename == newFile.lastPathComponent }))
        let bytes = try await AttachmentStore(rootURL: root.appending(path: "attachments")).data(for: metadata)
        expectNoDifference(bytes, newBytes)
        let uploads = try await references.uploads()
        #expect(!uploads.contains(where: { $0.metadata.filename == oldSecond.lastPathComponent }))
        if !lateFailure { #expect(!uploads.contains(where: { $0.metadata.filename == oldFile.lastPathComponent })) }
        model.removePendingAttachment(id: metadata.id)
        var remaining = try await references.uploads()
        while remaining.contains(where: { $0.metadata.id == metadata.id }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); remaining = try await references.uploads()
        }
        #expect(!remaining.contains(where: { $0.metadata.id == metadata.id }))
    }

    @Test(arguments: [false, true])
    @MainActor func finishingOneImportKeepsAnotherImportBusy(transition: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-composer-busy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let holds = ComposerImportSequence(firstFails: transition)
        defer { holds.first.release(); holds.second.release() }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try holds.inject($0) })
        await model.bootstrap()
        await model.registry.register(ComposerImportProvider())
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == model.selection }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        let firstFile = root.appending(path: "first.txt"), secondFile = root.appending(path: "second.txt")
        try Data("First import".utf8).write(to: firstFile)
        try Data("Second import".utf8).write(to: secondFile)
        let first = try #require(model.importAttachments([firstFile]))
        let deadline = ContinuousClock.now + .seconds(10)
        while !holds.first.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(holds.first.hasEntered)
        if transition { await model.cancelAutoReviewApprovals(nextAccountID: "other") }
        model.errorMessage = "Current account status"
        let second = try #require(model.importAttachments([secondFile]))
        holds.first.release()
        while !holds.second.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(holds.second.hasEntered)
        await first.value
        #expect(model.isImportingAttachments)
        expectNoDifference(model.errorMessage, "Current account status")
        expectNoDifference(model.pendingAttachments.map(\.filename), transition ? [] : [firstFile.lastPathComponent])
        holds.second.release(); await second.value
        #expect(!model.isImportingAttachments)
        expectNoDifference(model.pendingAttachments.map(\.filename), transition ? [secondFile.lastPathComponent] : [firstFile.lastPathComponent, secondFile.lastPathComponent])
        for metadata in model.pendingAttachments { model.removePendingAttachment(id: metadata.id) }
    }

    @Test(arguments: [false, true])
    @MainActor func accountClearsOnlyComposerUploadTokensAndPreservesSharedBytes(shared: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-composer-tokens-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let repository = try ConversationRepository(databaseURL: root.appending(path: "conversations.sqlite3"))
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        await model.registry.register(ComposerImportProvider())
        let id = try #require(model.selection)
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == id }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        let url = root.appending(path: "shared.txt"), bytes = Data("Same blob across accounts".utf8)
        try bytes.write(to: url)
        let originalImport = try #require(model.importAttachments([url])); await originalImport.value
        let metadata = try #require(model.pendingAttachments.first)
        let originalToken = try #require(try await references.uploads().first?.token)
        var otherUpload: StagedAttachment?
        let owner = AttachmentReferenceOwner(conversationID: id, messageID: UUID())
        if shared {
            model.conversations[ci].messages.append(.init(id: owner.messageID, role: .user, text: "Durable owner", attachments: [metadata]))
            try await repository.upsert(model.conversations[ci])
            try await lifecycle.addReference(metadata, owner: owner)
            otherUpload = try await lifecycle.stage(data: bytes, filename: "Other upload.txt", declaredMIMEType: "text/plain")
        }
        let original = model.conversations[ci]
        let originalCanonical = try await repository.conversation(id: id)
        await model.cancelAutoReviewApprovals(nextAccountID: "other")
        #expect(model.pendingAttachments.isEmpty)
        #expect(!model.isImportingAttachments)
        let replacementImport = try #require(model.importAttachments([url])); await replacementImport.value
        expectNoDifference(model.pendingAttachments.map(\.id), [metadata.id])
        expectNoDifference(model.conversations[ci], original)
        let deadline = ContinuousClock.now + .seconds(10)
        var uploads = try await references.uploads()
        while uploads.contains(where: { $0.token == originalToken }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); uploads = try await references.uploads()
        }
        #expect(!uploads.contains(where: { $0.token == originalToken }))
        expectNoDifference(uploads.count, shared ? 2 : 1)
        if let otherUpload { #expect(uploads.contains(where: { $0.token == otherUpload.id })) }
        model.removePendingAttachment(id: metadata.id)
        while uploads.count > (shared ? 1 : 0), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5)); uploads = try await references.uploads()
        }
        expectNoDifference(uploads.map(\.token), otherUpload.map { [$0.id] } ?? [])
        let referenceCount = try await references.referenceCount(blobID: metadata.id)
        expectNoDifference(referenceCount, shared ? 1 : 0)
        if let otherUpload {
            try await lifecycle.abort(otherUpload)
            let preservedBytes = try await lifecycle.data(for: metadata, owner: owner)
            expectNoDifference(preservedBytes, bytes)
            let canonical = try #require(try await repository.conversation(id: id))
            let expectedCanonical = try #require(originalCanonical)
            expectNoDifference(canonical, expectedCanonical)
        } else {
            // Removing the upload precedes the asynchronous CAS file move.
            // Observe its terminal state within the original deadline too.
            var state = try await references.blob(id: metadata.id)?.state
            while state != .quarantined, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
                state = try await references.blob(id: metadata.id)?.state
            }
            #expect(state == .quarantined)
        }
    }

    @Test @MainActor func currentAccountKeepsPartialSuccessAndDeduplicatesFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-composer-normal-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        await model.bootstrap()
        await model.registry.register(ComposerImportProvider())
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == model.selection }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        let first = root.appending(path: "first.txt"), duplicate = root.appending(path: "duplicate.txt")
        try Data("Same bytes".utf8).write(to: first); try Data("Same bytes".utf8).write(to: duplicate)
        let operation = try #require(model.importAttachments([root.appending(path: "missing.txt"), first, duplicate]))
        await operation.value
        #expect(!model.isImportingAttachments)
        #expect(model.errorMessage != nil)
        expectNoDifference(model.pendingAttachments.map(\.filename), [first.lastPathComponent])
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let uploads = try await references.uploads()
        expectNoDifference(uploads.count, 1)
    }

    @Test @MainActor func cancelledImportAbortsItsReturnedUploadWithoutPublishing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-composer-cancel-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let hold = ComposerImportHold(fails: false)
        defer { hold.release() }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            attachmentFaultInjector: { try hold.inject($0) })
        await model.bootstrap()
        await model.registry.register(ComposerImportProvider())
        let ci = try #require(model.conversations.firstIndex(where: { $0.id == model.selection }))
        model.conversations[ci].providerID = "composer-import"; model.conversations[ci].modelID = "test"
        await model.refreshModels()
        let url = root.appending(path: "cancelled.txt")
        try Data("Cancelled import bytes".utf8).write(to: url)
        hold.arm()
        let operation = try #require(model.importAttachments([url]))
        let deadline = ContinuousClock.now + .seconds(10)
        while !hold.hasEntered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hold.hasEntered)
        operation.cancel(); hold.release(); await operation.value
        #expect(!model.isImportingAttachments)
        #expect(model.pendingAttachments.isEmpty)
        #expect(model.errorMessage == nil)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        #expect(try await references.uploads().isEmpty)
    }
}
