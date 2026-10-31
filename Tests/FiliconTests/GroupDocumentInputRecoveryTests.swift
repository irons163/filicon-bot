import Foundation
import Testing
import CustomDump
import FiliconAgents
import FiliconAppServices
import FiliconDomain
import FiliconPersistence

@Suite("Group document input recovery", .serialized)
struct GroupDocumentInputRecoveryTests {
    private struct Fixture {
        let root: URL
        let groups: GroupService
        let lifecycle: AttachmentLifecycle
        let references: AttachmentReferenceRepository
        let group: AgentGroup
        let upload: StagedAttachment
        let owner: AttachmentReferenceOwner
        let input: PendingGroupDocumentInput
        let bytes: Data
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-document-recovery-\(UUID())")
        let agents = try AgentService(storeURL: root.appending(path: "agents.json"))
        let agent = try await agents.create(name: "Reader")
        let groups = try GroupService(agents: agents, storeURL: root.appending(path: "groups.json"))
        let group = try await groups.create(name: "Recovery", memberIDs: [agent.id])
        let lifecycle = try AttachmentLifecycle.live(applicationSupportDirectory: root)
        let references = try AttachmentReferenceRepository(databaseURL: root.appending(path: "attachment-index.sqlite"))
        let bytes = Data("isolated attachment bytes".utf8)
        let upload = try await lifecycle.stage(data: bytes, filename: "fixture.pdf", declaredMIMEType: "application/pdf")
        let owner = AttachmentReferenceOwner(conversationID: group.id, messageID: UUID())
        let input = try await lifecycle.beginGroupDocumentInput(owner: owner, documents: [upload.metadata])
        try await lifecycle.addReference(upload.metadata, owner: owner)
        return .init(root: root, groups: groups, lifecycle: lifecycle, references: references,
                     group: group, upload: upload, owner: owner, input: input, bytes: bytes)
    }

    @Test func interruptedInputRemovesOnlyItsOwnReference() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let other = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        try await f.lifecycle.addReference(f.upload.metadata, owner: other)
        let fence = try GroupDocumentInputFence.acquire(root: f.root); defer { fence.close() }
        try await GroupDocumentInputRecovery.recover(fence: fence, lifecycle: f.lifecycle, groups: f.groups)
        #expect(try await f.references.references(owner: f.owner).isEmpty)
        #expect(try await f.references.references(owner: other).map(\.blobID) == [f.upload.metadata.id])
        #expect(try await f.lifecycle.pendingGroupDocumentInputs().isEmpty)
        let otherBytes = try await f.lifecycle.data(for: f.upload.metadata, owner: other)
        expectNoDifference(otherBytes, f.bytes)
    }

    @Test func partiallyReferencedBatchCanBeReplayed() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.lifecycle.finishGroupDocumentInput(f.input)
        let second = try await f.lifecycle.stage(data: Data("second file".utf8), filename: "other.pdf", declaredMIMEType: "application/pdf")
        let owner = AttachmentReferenceOwner(conversationID: f.group.id, messageID: UUID())
        _ = try await f.lifecycle.beginGroupDocumentInput(owner: owner, documents: [f.upload.metadata, second.metadata])
        try await f.lifecycle.addReference(f.upload.metadata, owner: owner)
        let fence = try GroupDocumentInputFence.acquire(root: f.root); defer { fence.close() }
        try await GroupDocumentInputRecovery.recover(fence: fence, lifecycle: f.lifecycle, groups: f.groups)
        #expect(try await f.references.references(owner: owner).isEmpty)
        #expect(try await f.lifecycle.pendingGroupDocumentInputs().isEmpty)
        let originalBytes = try await f.lifecycle.data(for: f.upload.metadata, owner: f.owner)
        expectNoDifference(originalBytes, f.bytes)
    }

    @Test(arguments: [false, true])
    func savedInputKeepsOrRepairsItsReferenceAfterRecovery(removeReference: Bool) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.groups.postUserMessage("Review", groupID: f.group.id, files: [f.upload.metadata], messageID: f.owner.messageID)
        if removeReference { try await f.lifecycle.removeReference(blobID: f.upload.metadata.id, owner: f.owner) }
        let fence = try GroupDocumentInputFence.acquire(root: f.root); defer { fence.close() }
        try await GroupDocumentInputRecovery.recover(fence: fence, lifecycle: f.lifecycle, groups: f.groups)
        #expect(try await f.lifecycle.pendingGroupDocumentInputs().isEmpty)
        let savedBytes = try await f.lifecycle.data(for: f.upload.metadata, owner: f.owner)
        expectNoDifference(savedBytes, f.bytes)
    }

    @Test func savedInputWithMissingBytesKeepsTheRecoveryRecord() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try await f.groups.postUserMessage("Review", groupID: f.group.id, files: [f.upload.metadata], messageID: f.owner.messageID)
        let id = f.upload.metadata.id
        try FileManager.default.removeItem(at: f.root.appending(path: "attachments").appending(path: String(id.prefix(2))).appending(path: id))
        let fence = try GroupDocumentInputFence.acquire(root: f.root); defer { fence.close() }
        await #expect(throws: (any Error).self) {
            try await GroupDocumentInputRecovery.recover(fence: fence, lifecycle: f.lifecycle, groups: f.groups)
        }
        let pending = try await f.lifecycle.pendingGroupDocumentInputs()
        expectNoDifference(pending, [f.input])
    }

    @Test(arguments: ["mismatch", "corrupt", "missing-messages", "symlink"])
    func ambiguousOrUnreadableGroupNeverReleasesReferences(mode: String) async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        if mode == "mismatch" {
            _ = try await f.groups.postUserMessage("Different row", groupID: f.group.id, messageID: f.owner.messageID)
        } else if mode == "missing-messages" {
            let url = f.root.appending(path: "groups.json")
            var state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            state.removeValue(forKey: "roomMessages")
            try JSONSerialization.data(withJSONObject: state).write(to: url)
        } else if mode == "symlink" {
            let url = f.root.appending(path: "groups.json")
            let outside = f.root.appending(path: "other.json")
            try FileManager.default.copyItem(at: url, to: outside)
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        } else {
            try Data("invalid group state".utf8).write(to: f.root.appending(path: "groups.json"))
        }
        let fence = try GroupDocumentInputFence.acquire(root: f.root); defer { fence.close() }
        await #expect(throws: (any Error).self) {
            try await GroupDocumentInputRecovery.recover(fence: fence, lifecycle: f.lifecycle, groups: f.groups)
        }
        let pending = try await f.lifecycle.pendingGroupDocumentInputs()
        let preservedBytes = try await f.lifecycle.data(for: f.upload.metadata, owner: f.owner)
        expectNoDifference(pending, [f.input])
        expectNoDifference(preservedBytes, f.bytes)
    }

    @Test func crossProcessFenceRejectsConcurrentRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-document-fence-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let fence = try GroupDocumentInputFence.acquire(root: root)
        defer { fence.close() }
        func tryExternalLock() throws -> Int32 {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", "import fcntl,os,sys\nf=os.open(sys.argv[1],os.O_RDWR)\ntry:\n fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)\nexcept BlockingIOError:\n sys.exit(7)\nsys.exit(0)",
                root.appending(path: ".group-document-input.lock").path]
            try process.run(); process.waitUntilExit(); return process.terminationStatus
        }
        #expect(try tryExternalLock() == 7)
        fence.close()
        #expect(try tryExternalLock() == 0)
    }

    @Test func fenceRejectsSymlinkWithoutTouchingItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "group-document-lock-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "target")
        let bytes = Data("keep this file".utf8); try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".group-document-input.lock"), withDestinationURL: target)
        #expect(throws: GroupDocumentError.unavailable) { try GroupDocumentInputFence.acquire(root: root) }
        let actual = try Data(contentsOf: target)
        expectNoDifference(actual, bytes)
    }
}
