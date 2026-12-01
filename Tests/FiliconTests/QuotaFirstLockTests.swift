import Foundation
import Testing
import FiliconAppServices

private actor QuotaFirstLockGate {
    private var first: CheckedContinuation<Void, Never>?
    func wait() async {
        if let first { self.first = nil; first.resume(); return }
        await withCheckedContinuation { first = $0 }
    }
}

@Suite("Quota first lock acquisition")
struct QuotaFirstLockTests {
    @Test func symbolicLinkLockIsRejectedWithoutTouchingItsTarget() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "quota-lock-link-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "sentinel")
        try "unchanged".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appending(path: ".storage-quota.lock"), withDestinationURL: target)
        #expect(throws: (any Error).self) { _ = try StorageQuotaLedger(rootURL: root) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "unchanged")
    }
    @Test func concurrentFirstOpenDoesNotFail() async throws {
        for _ in 0..<32 {
            let root = FileManager.default.temporaryDirectory.appending(path: "quota-first-lock-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let gate = QuotaFirstLockGate()
            async let a: Void = acquire(root, gate: gate)
            async let b: Void = acquire(root, gate: gate)
            _ = try await (a, b)
        }
    }
    private func acquire(_ root: URL, gate: QuotaFirstLockGate) async throws {
        await gate.wait()
        _ = try StorageQuotaLedger(rootURL: root)
    }
}
