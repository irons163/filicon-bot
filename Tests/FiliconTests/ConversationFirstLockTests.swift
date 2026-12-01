import Foundation
import Darwin
import Testing
import FiliconDomain
import FiliconPersistence

private actor ConversationFirstLockGate {
    private var first: CheckedContinuation<Void, Never>?
    func wait() async {
        if let first { self.first = nil; first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

@Suite("Conversation first open")
struct ConversationFirstLockTests {
    @Test func hardLinkedRecoveryLockCannotChangeAnotherFilesPermissions() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "conversation-lock-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel"), file = root.appending(path: "conversations.sqlite3")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        #expect(chmod(target.path, 0o644) == 0)
        #expect(link(target.path, root.appending(path: ".conversations.sqlite3.recovery.lock").path) == 0)
        #expect(throws: (any Error).self) { _ = try ConversationRepository(databaseURL: file) }
        var info = stat()
        #expect(stat(target.path, &info) == 0 && info.st_mode & 0o777 == 0o644)
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test(arguments: ["symlink", "fifo"])
    func nonRegularRecoveryLockIsRejected(kind: String) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "conversation-lock-special-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel"), file = root.appending(path: "conversations.sqlite3")
        let lock = root.appending(path: ".conversations.sqlite3.recovery.lock")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        if kind == "symlink" { try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target) }
        else { #expect(mkfifo(lock.path, 0o600) == 0) }
        #expect(throws: (any Error).self) { _ = try ConversationRepository(databaseURL: file) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test func concurrentFirstOpenDoesNotFail() async throws {
        for _ in 0..<16 {
            let root = FileManager.default.temporaryDirectory.appending(path: "conversation-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "conversations.sqlite3"), gate = ConversationFirstLockGate()
            async let a: Void = acquire(file, gate: gate)
            async let b: Void = acquire(file, gate: gate)
            _ = try await (a, b)
        }
    }
    @Test func concurrentReopenPreservesExistingConversation() async throws {
        for _ in 0..<8 {
            let root = FileManager.default.temporaryDirectory.appending(path: "conversation-reopen-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "conversations.sqlite3")
            let initial = try ConversationRepository(databaseURL: file)
            let chat = Conversation(title: "Existing", messages: [.init(role: .user, text: "Preserve this history")])
            try await initial.save([chat])
            let gate = ConversationFirstLockGate()
            async let a: Void = reopen(file, expected: chat.id, gate: gate)
            async let b: Void = reopen(file, expected: chat.id, gate: gate)
            _ = try await (a, b)
            #expect(try await initial.conversation(id: chat.id)?.messages.map(\.text) == ["Preserve this history"])
        }
    }
    @Test func reopeningDatabaseAtPrivateTemporaryPathPreservesConversation() async throws {
        let root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "filicon-conversation-reopen-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "conversations.sqlite3")
        let chat = Conversation(title: "Existing", messages: [.init(role: .user, text: "Preserve this history")])
        try await ConversationRepository(databaseURL: file).save([chat])
        let reopened = try ConversationRepository(databaseURL: file)
        #expect(try await reopened.conversation(id: chat.id)?.messages.map(\.text) == ["Preserve this history"])

        let alias = root.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        #expect(throws: PersistenceError.unsafePath(alias.path)) {
            _ = try ConversationRepository(databaseURL: alias.appending(path: "conversations.sqlite3"))
        }
        let traversal = URL(fileURLWithPath: root.path + "/../conversations.sqlite3")
        #expect(throws: PersistenceError.unsafePath(traversal.path)) {
            _ = try ConversationRepository(databaseURL: traversal)
        }
    }
    private func acquire(_ file: URL, gate: ConversationFirstLockGate) async throws {
        await gate.wait()
        let repository = try ConversationRepository(databaseURL: file)
        #expect(repository.initialRecoveryReport == nil)
        #expect(try await repository.schemaVersion() == ConversationRepository.currentSchemaVersion)
    }
    private func reopen(_ file: URL, expected: UUID, gate: ConversationFirstLockGate) async throws {
        await gate.wait()
        let repository = try ConversationRepository(databaseURL: file)
        #expect(repository.initialRecoveryReport == nil)
        #expect(try await repository.conversation(id: expected)?.messages.map(\.text) == ["Preserve this history"])
    }
}
