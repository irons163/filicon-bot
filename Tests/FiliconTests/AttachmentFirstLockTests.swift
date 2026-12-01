import Foundation
import Testing
import FiliconAppServices
import FiliconPersistence

private actor AttachmentFirstLockGate {
    private var first: CheckedContinuation<Void, Never>?
    func wait() async {
        if let first { self.first = nil; first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

@Suite("Attachment first lock acquisition")
struct AttachmentFirstLockTests {
    @Test func symbolicLinkLockIsRejectedWithoutTouchingItsTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "attachment-lock-link-\(UUID())")
        let attachments = root.appending(path: "attachments")
        try FileManager.default.createDirectory(at: attachments, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: attachments.appending(path: ".lifecycle.lock"), withDestinationURL: target)
        let lifecycle = AttachmentLifecycle(store: AttachmentStore(rootURL: attachments),
            references: try AttachmentReferenceRepository(databaseURL: root.appending(path: "index.sqlite3")))
        await #expect(throws: (any Error).self) { try await lifecycle.withExclusiveStorageSnapshot {} }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test func concurrentFirstOpenDoesNotFail() async throws {
        for _ in 0..<32 {
            let root = FileManager.default.temporaryDirectory.appending(path: "attachment-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = AttachmentStore(rootURL: root.appending(path: "attachments"))
            let database = root.appending(path: "index.sqlite3")
            let a = AttachmentLifecycle(store: store, references: try AttachmentReferenceRepository(databaseURL: database))
            let b = AttachmentLifecycle(store: store, references: try AttachmentReferenceRepository(databaseURL: database))
            let gate = AttachmentFirstLockGate()
            async let x: Void = acquire(a, gate: gate)
            async let y: Void = acquire(b, gate: gate)
            _ = try await (x, y)
        }
    }
    private func acquire(_ lifecycle: AttachmentLifecycle, gate: AttachmentFirstLockGate) async throws {
        await gate.wait()
        try await lifecycle.withExclusiveStorageSnapshot {}
    }
}
