import Foundation
import Testing
@testable import FiliconChannels

private actor ChannelFirstLockGate {
    private var first: CheckedContinuation<Void, Never>?
    func wait() async {
        if let first { self.first = nil; first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

@Suite("Channel first lock acquisition")
struct ChannelFirstLockTests {
    @Test func symbolicLinkLockIsRejectedWithoutTouchingItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-lock-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel"), file = root.appending(path: "channels.json")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".channels.json.lock"), withDestinationURL: target)
        #expect(throws: (any Error).self) { try ChannelStoreLock.withLock(file) {} }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test func concurrentFirstOpenDoesNotFail() async throws {
        for _ in 0..<32 {
            let root = FileManager.default.temporaryDirectory.appending(path: "channel-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appending(path: "channels.json"), gate = ChannelFirstLockGate()
            async let a: Void = acquire(file, gate: gate)
            async let b: Void = acquire(file, gate: gate)
            _ = try await (a, b)
        }
    }
    private func acquire(_ file: URL, gate: ChannelFirstLockGate) async throws {
        await gate.wait()
        try ChannelStoreLock.withLock(file) {}
    }
}
