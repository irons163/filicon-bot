import Foundation
import Testing
@testable import FiliconAppServices
import FiliconDomain

private final class AttachmentInstallGate: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation = DispatchSemaphore(value: 0)
    private var reached = false
    func checkpoint() {
        lock.lock(); reached = true; lock.unlock()
        _ = continuation.wait(timeout: .now() + 20)
    }
    func entered() -> Bool { lock.lock(); defer { lock.unlock() }; return reached }
    func release() { continuation.signal() }
}

@Suite("Attachment atomic installation")
struct AttachmentAtomicInstallationTests {
    @Test(arguments: ["file", "data", "prepared"])
    func existingBlobIsReadableWhileInstallerIsPaused(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "attachment-install-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data(repeating: 42, count: 128 * 1_024)
        let input = root.appending(path: "source.bin")
        try bytes.write(to: input)
        let blobRoot = root.appending(path: "blobs"), gate = AttachmentInstallGate()
        let first = AttachmentStore(rootURL: blobRoot, installCheckpoint: { gate.checkpoint() })
        let second = AttachmentStore(rootURL: blobRoot)
        let prepared = try PreparedAgentPublicationFile(bytes: bytes, filename: "source.bin")
        let installing = Task.detached {
            switch mode {
            case "file": try await first.ingest(fileURL: input, declaredMIMEType: "application/octet-stream")
            case "data": try await first.ingest(data: bytes, filename: "source.bin", declaredMIMEType: "application/octet-stream")
            default: try await first.ingest(prepared: prepared, createdAt: Date(timeIntervalSince1970: 1))
            }
        }
        defer { gate.release(); installing.cancel() }
        for _ in 0..<500 where !gate.entered() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gate.entered())
        let reused = try await second.ingest(data: bytes, filename: "source.bin", declaredMIMEType: "application/octet-stream")
        gate.release()
        let installed = try await installing.value
        #expect(installed.id == reused.id)
        #expect(try await second.data(for: reused) == bytes)
    }
}
