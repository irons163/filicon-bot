import Foundation
import Testing
import FiliconAppServices
import FiliconDomain
import FiliconPersistence

@Suite("Durable direct thread attachment drafts")
struct DirectThreadDraftRecoveryTests {
    @Test(arguments: [false, true])
    func pendingSendRecoveryUsesTheDurableTranscript(saved: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachments.sqlite"))
        let files = AttachmentStore(rootURL: directory.appending(path: "attachments"))
        let lifecycle = AttachmentLifecycle(store: files, references: references)
        let conversations = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        let root = ChatMessage(role: .user, text: "Root")
        var chat = Conversation(providerID: "test", modelID: "test", messages: [root])
        let scope = DirectThreadDraftAttachmentScope(accountID: "account-a", conversationID: chat.id, rootID: root.id)
        let upload = try await lifecycle.stage(data: Data("recover these bytes".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        #expect(try await lifecycle.pinDirectThreadDraftUpload(upload, scope: scope))
        let message = ChatMessage(role: .user, text: "Reply", attachments: [upload.metadata], replyToMessageID: root.id, branched: true)
        try await lifecycle.reserveDirectThreadDraftSend(scope: scope, uploads: [upload], messageID: message.id)
        if saved { chat.messages.append(message) }
        try await conversations.save([chat])
        let fence = try DirectThreadDraftInputFence.acquire(root: directory)
        defer { fence.close() }
        try await DirectThreadDraftInputRecovery.recover(fence: fence, lifecycle: lifecycle, conversations: conversations)
        #expect(try await lifecycle.pendingDirectThreadDraftUploads().isEmpty)
        if saved {
            #expect(try await lifecycle.directThreadDraftUploads(scope: scope).isEmpty)
            #expect(try await references.referenceCount(blobID: upload.metadata.id) == 1)
        } else {
            #expect(try await lifecycle.directThreadDraftUploads(scope: scope).map(\.id) == [upload.id])
            #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
        }
    }

    @Test func pinnedUploadsSurviveExpiryAndStayAccountScoped() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-expiry-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachments.sqlite"))
        let files = AttachmentStore(rootURL: directory.appending(path: "attachments"))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let initial = AttachmentLifecycle(store: files, references: references, clock: { start })
        let later = AttachmentLifecycle(store: files, references: references, clock: { start.addingTimeInterval(172_800) })
        let scope = DirectThreadDraftAttachmentScope(accountID: "account-a", conversationID: UUID(), rootID: UUID())
        let other = DirectThreadDraftAttachmentScope(accountID: "account-b", conversationID: scope.conversationID, rootID: scope.rootID)
        let kept = try await initial.stage(data: Data("kept".utf8), filename: "kept.txt", declaredMIMEType: "text/plain")
        _ = try await initial.stage(data: Data("expired".utf8), filename: "expired.txt", declaredMIMEType: "text/plain")
        #expect(try await initial.pinDirectThreadDraftUpload(kept, scope: scope))
        _ = try await later.reconcile()
        #expect(try await later.directThreadDraftUploads(scope: scope).map(\.id) == [kept.id])
        #expect(try await later.directThreadDraftUploads(scope: other).isEmpty)
        #expect(try await references.uploads().map(\.token) == [kept.id])
    }

    @Test func ambiguousSavedMessageKeepsItsPendingUpload() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "filicon-thread-ambiguous-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let references = try AttachmentReferenceRepository(databaseURL: directory.appending(path: "attachments.sqlite"))
        let lifecycle = AttachmentLifecycle(store: AttachmentStore(rootURL: directory.appending(path: "attachments")), references: references)
        let conversations = ConversationStore(fileURL: directory.appending(path: "conversations.json"))
        let root = ChatMessage(role: .user, text: "Root")
        var chat = Conversation(providerID: "test", modelID: "test", messages: [root])
        let scope = DirectThreadDraftAttachmentScope(accountID: "local", conversationID: chat.id, rootID: root.id)
        let upload = try await lifecycle.stage(data: Data("still needed".utf8), filename: "draft.txt", declaredMIMEType: "text/plain")
        #expect(try await lifecycle.pinDirectThreadDraftUpload(upload, scope: scope))
        let unrelated = ChatMessage(role: .user, text: "Not the reserved reply")
        try await lifecycle.reserveDirectThreadDraftSend(scope: scope, uploads: [upload], messageID: unrelated.id)
        chat.messages.append(unrelated)
        try await conversations.save([chat])
        let fence = try DirectThreadDraftInputFence.acquire(root: directory)
        defer { fence.close() }
        do {
            try await DirectThreadDraftInputRecovery.recover(fence: fence, lifecycle: lifecycle, conversations: conversations)
            Issue.record("Ambiguous evidence must not consume the upload")
        } catch { }
        #expect(try await lifecycle.pendingDirectThreadDraftUploads().map(\.upload.id) == [upload.id])
        #expect(try await references.referenceCount(blobID: upload.metadata.id) == 0)
    }
}
