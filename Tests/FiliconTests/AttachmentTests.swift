import CryptoKit
import Darwin
import Foundation
import Testing
import XCTest
import IOKit
import FiliconDomain
import FiliconAppServices
import FiliconPersistence

private enum AttachmentIngestFailure: Error { case interrupted }

private final class AttachmentIngestHold: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private let point: AttachmentStoreFaultPoint
    private let fail: Bool
    private var entered = false, released = false
    init(point: AttachmentStoreFaultPoint, fail: Bool) { self.point = point; self.fail = fail }
    var hasEntered: Bool { lock.withLock { entered } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentStoreFaultPoint) throws {
        guard point == self.point else { return }
        let first = lock.withLock {
            if entered { return false }
            entered = true; return true
        }
        guard first else { return }
        #expect(gate.wait(timeout: .now() + 10) == .success)
        if fail { throw AttachmentIngestFailure.interrupted }
    }
}

private final class AttachmentFileProbe: @unchecked Sendable {
    private let lock = NSLock(), gate = DispatchSemaphore(value: 0)
    private let holdDuplicate: Bool
    private var attempted = false, duplicate = false, finished = false, released = false
    init(holdDuplicate: Bool = false) { self.holdDuplicate = holdDuplicate }
    var hasAttempted: Bool { lock.withLock { attempted } }
    var hasValidatedDuplicate: Bool { lock.withLock { duplicate } }
    var hasFinished: Bool { lock.withLock { finished } }
    func finish() { lock.withLock { finished = true } }
    func release() { lock.withLock { if !released { released = true; gate.signal() } } }
    func inject(_ point: AttachmentStoreFaultPoint) {
        if point == .beforeFileCoordination { lock.withLock { attempted = true }; return }
        guard point == .afterDuplicateValidation else { return }
        let shouldWait = lock.withLock {
            let first = !duplicate; duplicate = true
            return holdDuplicate && first
        }
        if shouldWait { #expect(gate.wait(timeout: .now() + 10) == .success) }
    }
}

private struct AttachmentProcessRequest: Codable, Sendable {
    var root: URL
    var database: URL
    var directory: URL
    var operation: String
    var pause: String?
    var metadata: AttachmentMetadata
    var owner: AttachmentReferenceOwner
    var bytes: Data
    var now: Date
}

private struct AttachmentProcessResponse: Codable {
    var pid: Int32
    var database: String
    var operation: String
    var metadata: AttachmentMetadata
    var deleted: Int?
    var error: String?
    var consoleLocked: Bool?
}

private enum AttachmentProcessFailure: Error { case timedOut, unsupportedOperation }

private func attachmentProcessSignal(_ directory: URL, _ name: String) throws {
    try Data().write(to: directory.appending(path: name), options: .atomic)
}

private func attachmentProcessConsoleLocked() -> Bool? {
    let root = IORegistryGetRootEntry(kIOMainPortDefault)
    guard root != 0 else { return nil }
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
}

private func attachmentProcessFailureProbe(_ request: AttachmentProcessRequest) {
    let active = request.root.appending(path: String(request.metadata.id.prefix(2))).appending(path: request.metadata.id)
    var values = ["consoleLocked": attachmentProcessConsoleLocked().map(String.init) ?? "unavailable"]
    var info = stat()
    if lstat(active.path, &info) == 0 { values["mode"] = String(info.st_mode); values["size"] = String(info.st_size) }
    let descriptor = Darwin.open(active.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if descriptor < 0 { values["open_errno"] = String(errno) }
    else {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        do {
            let bytes = try handle.read(upToCount: Int(request.metadata.byteCount) + 1) ?? Data()
            values["read_count"] = String(bytes.count)
            values["sha256"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        } catch { values["read_error"] = String(describing: error) }
    }
    try? JSONEncoder().encode(values).write(to: request.directory.appending(path: "failure-probe.json"), options: .atomic)
}

private func attachmentProcessWait(_ directory: URL, _ name: String) async throws {
    let deadline = ContinuousClock.now + .seconds(15)
    while !FileManager.default.fileExists(atPath: directory.appending(path: name).path) {
        guard ContinuousClock.now < deadline else { throw AttachmentProcessFailure.timedOut }
        try await Task.sleep(for: .milliseconds(5))
    }
}

// Registered only in the explicitly configured native XCTest child process.
final class AttachmentLifecycleProcessWorker: XCTestCase {
    override class var defaultTestSuite: XCTestSuite {
        guard ProcessInfo.processInfo.environment["FILICON_ATTACHMENT_PROCESS_REQUEST"] != nil else {
            return XCTestSuite(name: "Attachment lifecycle child worker (inactive)")
        }
        return super.defaultTestSuite
    }

    func testRunLifecycle() async throws {
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["FILICON_ATTACHMENT_PROCESS_REQUEST"])
        let request = try JSONDecoder().decode(AttachmentProcessRequest.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        func signal(_ name: String) throws { try attachmentProcessSignal(request.directory, name) }
        let hold: @Sendable (String) throws -> Void = { marker in
            try attachmentProcessSignal(request.directory, marker)
            let deadline = ContinuousClock.now + .seconds(15)
            while !FileManager.default.fileExists(atPath: request.directory.appending(path: "release").path) {
                guard ContinuousClock.now < deadline else { throw AttachmentProcessFailure.timedOut }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        let store = AttachmentStore(rootURL: request.root, faultInjector: { point in
            if point == .beforeFileCoordination { try attachmentProcessSignal(request.directory, "attempted-file") }
            if request.pause == "duplicate", point == .afterDuplicateValidation { try hold("held-root") }
        })
        let repository = try AttachmentReferenceRepository(databaseURL: request.database)
        let lifecycle = AttachmentLifecycle(store: store, references: repository,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { request.now },
            faultInjector: { point in
                if point == .afterBlobWriteBeforeUploadIndex { try attachmentProcessSignal(request.directory, "blob-written") }
                if point == .afterCommitDatabase { try attachmentProcessSignal(request.directory, "sql-committed") }
                if request.pause == "garbage", point == .afterGarbageCollectionValidation { try hold("held-sql") }
            })
        try signal("ready")
        try await attachmentProcessWait(request.directory, "start")
        var response = AttachmentProcessResponse(pid: ProcessInfo.processInfo.processIdentifier, database: request.database.path,
            operation: request.operation, metadata: request.metadata, consoleLocked: attachmentProcessConsoleLocked())
        do {
            switch request.operation {
            case "remove": try await lifecycle.removeReference(blobID: request.metadata.id, owner: request.owner)
            case "add": try await lifecycle.addReference(request.metadata, owner: request.owner)
            case "garbage": response.deleted = try await lifecycle.collectGarbage().deleted
            case "stage-data", "stage-file", "stage-prepared":
                let upload: StagedAttachment
                if request.operation == "stage-file" {
                    upload = try await lifecycle.stage(fileURL: request.root.deletingLastPathComponent().appending(path: "source.txt"), declaredMIMEType: "text/plain")
                } else if request.operation == "stage-prepared" {
                    upload = try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: request.bytes, filename: "peer.txt"))
                } else {
                    upload = try await lifecycle.stage(data: request.bytes, filename: request.metadata.filename, declaredMIMEType: request.metadata.mimeType)
                }
                response.metadata = try await lifecycle.commit(upload, to: request.owner)
                let savedBytes = try await lifecycle.data(for: response.metadata, owner: request.owner)
                XCTAssertEqual(savedBytes, request.bytes)
            default: throw AttachmentProcessFailure.unsupportedOperation
            }
            try JSONEncoder().encode(response).write(to: request.directory.appending(path: "response.json"), options: .atomic)
        } catch {
            attachmentProcessFailureProbe(request)
            response.error = String(describing: error)
            try? JSONEncoder().encode(response).write(to: request.directory.appending(path: "response.json"), options: .atomic)
            throw error
        }
    }
}

private final class AttachmentLifecycleChild: @unchecked Sendable {
    let process = Process()
    let request: AttachmentProcessRequest
    let log: URL
    private let lock = NSLock()
    private var exited = false
    var hasExited: Bool { lock.withLock { exited } }

    init(_ request: AttachmentProcessRequest) throws {
        self.request = request
        log = request.directory.appending(path: "process.log")
        try FileManager.default.createDirectory(at: request.directory, withIntermediateDirectories: true)
        let input = request.directory.appending(path: "request.json")
        try JSONEncoder().encode(request).write(to: input, options: .atomic)
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", NSStringFromClass(AttachmentLifecycleProcessWorker.self),
            Bundle(for: AttachmentLifecycleProcessWorker.self).bundleURL.path]
        try JSONEncoder().encode(process.arguments).write(to: request.directory.appending(path: "launch.json"), options: .atomic)
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "FILICON_ATTACHMENT_PROCESS_REQUEST": input.path]
        for key in ["HOME", "USER", "TMPDIR", "DEVELOPER_DIR", "SDKROOT", "DYLD_FRAMEWORK_PATH", "DYLD_LIBRARY_PATH"] {
            if let value = ProcessInfo.processInfo.environment[key] { environment[key] = value }
        }
        process.environment = environment
        process.currentDirectoryURL = request.root.deletingLastPathComponent()
        process.standardOutput = output; process.standardError = output
        process.terminationHandler = { [weak self] _ in self?.lock.withLock { self?.exited = true } }
        try process.run()
    }

    func signal(_ name: String) throws { try attachmentProcessSignal(request.directory, name) }
    func stop() { if process.isRunning { process.terminate() } }
    func finish(success: Bool = true) async throws -> AttachmentProcessResponse? {
        let deadline = ContinuousClock.now + .seconds(15)
        while !hasExited {
            guard ContinuousClock.now < deadline else { stop(); throw AttachmentProcessFailure.timedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
        if success {
            #expect(process.terminationStatus == 0, Comment(rawValue: (try? String(contentsOf: log, encoding: .utf8)) ?? "Child exited without a log"))
            let response = try JSONDecoder().decode(AttachmentProcessResponse.self, from: Data(contentsOf: request.directory.appending(path: "response.json")))
            #expect(response.pid == process.processIdentifier)
            #expect(response.database == request.database.path)
            #expect(response.error == nil)
            return response
        }
        #expect(process.terminationStatus != 0)
        return nil
    }
}

@Suite("Attachment store")
struct AttachmentTests {
    @Test(arguments: [AttachmentStoreFaultPoint.afterSourceChunkCopy, .beforeTemporaryInstall],
        ["none", "rewrite", "truncate", "append", "restore-size", "rename", "unlink", "chmod", "hardlink"]
            .flatMap { mutation in [false, true].map { (mutation, $0) } })
    func fileIngestRejectsSourceChangesDuringCopy(point: AttachmentStoreFaultPoint, scenario: (String, Bool)) async throws {
        try await verifySourceStability(point: point, mutation: scenario.0, cached: scenario.1, byteCount: 3 * 256 * 1_024 + 19)
    }

    @Test(arguments: [0, 13, 256 * 1_024 + 1], ["none", "rewrite", "truncate", "append"])
    func fileIngestRechecksSourceBeforeReading(byteCount: Int, mutation: String) async throws {
        try await verifySourceStability(point: .afterTemporaryFileCreation, mutation: mutation, cached: false, byteCount: byteCount)
    }

    private func verifySourceStability(point: AttachmentStoreFaultPoint, mutation: String, cached: Bool, byteCount: Int) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-source-stability-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let root = sandbox.appending(path: "blobs"), source = sandbox.appending(path: "source.txt")
        let retained = sandbox.appending(path: "retained"), linked = sandbox.appending(path: "linked")
        let marker = sandbox.appending(path: "mutated"), outside = sandbox.appending(path: "keep")
        let original = Data(repeating: 42, count: byteCount), changed = Data(repeating: 43, count: byteCount)
        let appended = Data(repeating: 43, count: 17), id = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        try original.write(to: source); try original.write(to: outside)
        let initial = AttachmentStore(rootURL: root)
        let existing = cached ? try await initial.ingest(prepared: PreparedAgentPublicationFile(bytes: original, filename: "cached.txt"), createdAt: .now) : nil
        let store = AttachmentStore(rootURL: root, faultInjector: { event in
            guard event == point, !FileManager.default.fileExists(atPath: marker.path) else { return }
            try Data().write(to: marker)
            if ["rewrite", "truncate", "append", "restore-size"].contains(mutation) {
                let writer = try FileHandle(forWritingTo: source); defer { try? writer.close() }
                if mutation == "truncate" { try writer.truncate(atOffset: UInt64(original.count / 2)) }
                else if mutation == "append" { try writer.seekToEnd(); try writer.write(contentsOf: appended) }
                else {
                    if mutation == "restore-size" { try writer.truncate(atOffset: 0) }
                    try writer.write(contentsOf: changed)
                }
                try writer.synchronize()
                // A definite, distinct timestamp avoids depending on the host
                // filesystem's timestamp resolution in a fast injected write.
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: source.path)
            } else if mutation == "rename" {
                try FileManager.default.moveItem(at: source, to: retained)
                try changed.write(to: source)
            } else if mutation == "unlink" { try FileManager.default.removeItem(at: source) }
            else if mutation == "chmod" { try #require(chmod(source.path, 0) == 0) }
            else if mutation == "hardlink" { try #require(link(source.path, linked.path) == 0) }
        })
        let changesContent = ["rewrite", "truncate", "append", "restore-size"].contains(mutation)
        do {
            let metadata = try await store.ingest(fileURL: source)
            #expect(!changesContent)
            if !changesContent {
                #expect(metadata.id == id && metadata.byteCount == Int64(original.count))
                #expect(try await store.data(for: metadata) == original)
            }
        } catch {
            #expect(changesContent)
            #expect(error as? AttachmentStoreError == .sourceChanged(filename: "source.txt"))
            #expect(error.localizedDescription.contains("source.txt"))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let inventory = try await store.inventory()
        #expect(inventory.active == (cached || !changesContent ? [id: Int64(original.count)] : [:]))
        #expect(inventory.temporaryFiles.isEmpty)
        if let existing { #expect(try await store.data(for: existing) == original) }
        #expect(try Data(contentsOf: outside) == original)
        if mutation == "chmod" { try #require(chmod(source.path, 0o600) == 0) }
        if mutation == "unlink" { #expect(transferFileIdentity(source) == nil) }
        else {
            let expected: Data
            if mutation == "truncate" { expected = Data(original.prefix(original.count / 2)) }
            else if mutation == "append" { expected = original + appended }
            else if ["rewrite", "restore-size", "rename"].contains(mutation) { expected = changed }
            else { expected = original }
            #expect(try Data(contentsOf: source) == expected)
        }
        if mutation == "rename" { #expect(try Data(contentsOf: retained) == original) }
        if mutation == "hardlink" { #expect(try Data(contentsOf: linked) == original) }
        // Repair only this sandbox, after all failure and witness assertions.
        for otherID in inventory.active.keys where otherID != id { try await initial.remove(id: otherID) }
        try original.write(to: source, options: .atomic)
        let retry = try await initial.ingest(fileURL: source)
        #expect(try await initial.data(for: retry) == original)
        #expect(try await initial.inventory().active == [id: Int64(original.count)])
        #expect(try await initial.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: [AttachmentStoreFaultPoint.afterSourceParentOpen, .beforeSourceFileOpen, .afterSourceFileOpen],
        ["parent", "ancestor"].flatMap { scope in ["none", "link", "directory", "missing"].map { (scope, $0) } })
    func fileIngestPinsResolvedParentBeforeLeafOpen(point: AttachmentStoreFaultPoint, scenario: (String, String)) async throws {
        let (scope, replacement) = scenario
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-pinned-parent-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let selected = sandbox.appending(path: "selected"), parent = selected.appending(path: "nested")
        let root = sandbox.appending(path: "blobs"), source = parent.appending(path: "source.txt")
        let outside = sandbox.appending(path: "outside"), retained = sandbox.appending(path: "retained")
        let marker = sandbox.appending(path: "replacement-identity")
        let original = Data(repeating: 42, count: 256 * 1_024 + 1), changed = Data(repeating: 43, count: original.count + 2)
        let target = scope == "parent" ? parent : selected
        let relative = scope == "parent" ? "source.txt" : "nested/source.txt"
        let externalSource = outside.appending(path: relative)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalSource.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: source); try changed.write(to: externalSource)
        try changed.write(to: outside.appending(path: "keep"))
        let outsideNames = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
        let store = AttachmentStore(rootURL: root, faultInjector: { event in
            guard event == point else { return }
            if replacement != "none" {
                try FileManager.default.moveItem(at: target, to: retained)
                if replacement == "link" { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside) }
                else if replacement == "directory" {
                    let leaf = target.appending(path: relative)
                    try FileManager.default.createDirectory(at: leaf.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try changed.write(to: leaf)
                }
            }
            if replacement != "missing" {
                var info = stat(); try #require(lstat(target.path, &info) == 0)
                try "\(info.st_mode):\(info.st_ino):\(info.st_size)".write(to: marker, atomically: true, encoding: .utf8)
            }
        })
        do {
            let metadata = try await store.ingest(fileURL: source)
            #expect(metadata.id == SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined())
            #expect(metadata.byteCount == Int64(original.count))
            #expect(try await store.data(for: metadata) == original)
        } catch { Issue.record("Pinned source directory changed the ingest: \(error)") }
        #expect(try await store.inventory().temporaryFiles.isEmpty)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted() == outsideNames)
        #expect(try Data(contentsOf: externalSource) == changed)
        #expect(try Data(contentsOf: outside.appending(path: "keep")) == changed)
        if replacement == "missing" { #expect(transferFileIdentity(target) == nil) }
        else { #expect(transferFileIdentity(target) == (try String(contentsOf: marker, encoding: .utf8))) }
        if replacement != "none" {
            #expect(try Data(contentsOf: retained.appending(path: relative)) == original)
            if replacement == "directory" { #expect(try Data(contentsOf: source) == changed) }
            if replacement == "link" { #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == outside.path) }
            if replacement != "missing" { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: retained, to: target)
        }
        let retry = try await AttachmentStore(rootURL: root).ingest(fileURL: source)
        #expect(try await store.data(for: retry) == original)
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["none", "link", "directory", "missing", "file", "denied"])
    func fileIngestResolvesParentAtPinTime(replacement: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-parent-open-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let parent = sandbox.appending(path: "selected"), source = parent.appending(path: "source.txt")
        let root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside"), retained = sandbox.appending(path: "retained")
        let original = Data("Original selected directory".utf8), changed = Data("Directory resolved at pin time".utf8)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try original.write(to: source); try changed.write(to: outside.appending(path: "source.txt"))
        let store = AttachmentStore(rootURL: root, faultInjector: { event in
            guard event == .beforeSourceParentOpen, replacement != "none" else { return }
            try FileManager.default.moveItem(at: parent, to: retained)
            if replacement == "link" { try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside) }
            else if replacement == "directory" || replacement == "denied" {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
                try changed.write(to: source)
                if replacement == "denied" { try #require(chmod(parent.path, 0) == 0) }
            } else if replacement == "file" { try changed.write(to: parent) }
        })
        let succeeds = ["none", "link", "directory"].contains(replacement)
        do {
            let metadata = try await store.ingest(fileURL: source)
            #expect(succeeds)
            #expect(try await store.data(for: metadata) == (replacement == "none" ? original : changed))
        } catch {
            #expect(!succeeds)
            #expect((error as? POSIXError)?.code == (replacement == "missing" ? .ENOENT : replacement == "file" ? .ENOTDIR : .EACCES))
        }
        #expect(try await store.inventory().temporaryFiles.isEmpty)
        #expect(try await store.inventory().active.isEmpty == !succeeds)
        #expect(try Data(contentsOf: outside.appending(path: "source.txt")) == changed)
        if replacement == "denied" { try #require(chmod(parent.path, 0o700) == 0) }
        if replacement != "none" {
            #expect(try Data(contentsOf: retained.appending(path: "source.txt")) == original)
            if replacement != "missing" { try FileManager.default.removeItem(at: parent) }
            try FileManager.default.moveItem(at: retained, to: parent)
        }
        let retry = try await AttachmentStore(rootURL: root).ingest(fileURL: source)
        #expect(try await store.data(for: retry) == original)
    }

    @Test(arguments: ["direct", "parent-link", "ancestor-link"], [mode_t(0o100), 0o500, 0o700])
    func fileIngestSupportsSearchOnlyAndLinkedParents(layout: String, permissions: mode_t) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-parent-permission-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let selected = sandbox.appending(path: "selected"), actual = sandbox.appending(path: "actual")
        let parent = actual.appending(path: "nested"), root = sandbox.appending(path: "blobs")
        let filename = "source #資料.txt", original = Data("Search permission is sufficient".utf8)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try original.write(to: parent.appending(path: filename))
        let source: URL
        if layout == "direct" { source = parent.appending(path: filename) }
        else {
            try FileManager.default.createSymbolicLink(at: selected, withDestinationURL: layout == "parent-link" ? parent : actual)
            source = (layout == "parent-link" ? selected : selected.appending(path: "nested")).appending(path: filename)
        }
        try #require(chmod(parent.path, permissions) == 0)
        defer { _ = chmod(parent.path, 0o700) }
        let store = AttachmentStore(rootURL: root), metadata = try await store.ingest(fileURL: source)
        #expect(metadata.filename == filename && metadata.mimeType == "text/plain")
        #expect(try await store.data(for: metadata) == original)
        #expect(try Data(contentsOf: parent.appending(path: filename)) == original)
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["none", "regular", "link", "dangling-link", "directory", "fifo", "missing", "oversized", "denied"])
    func fileIngestRevalidatesSourceAtOpen(replacement: String) async throws {
        try await verifyFileSourceReplacement(replacement, afterOpen: false)
    }

    @Test(arguments: ["none", "regular", "link", "dangling-link", "directory", "missing"])
    func fileIngestKeepsItsOpenedSource(replacement: String) async throws {
        try await verifyFileSourceReplacement(replacement, afterOpen: true)
    }

    private func verifyFileSourceReplacement(_ replacement: String, afterOpen: Bool) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-source-open-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let root = sandbox.appending(path: "blobs"), source = sandbox.appending(path: "source.txt")
        let retained = sandbox.appending(path: "retained"), protected = sandbox.appending(path: "protected")
        let absent = sandbox.appending(path: "absent"), fifo = sandbox.appending(path: "fifo")
        let marker = sandbox.appending(path: "replacement-identity"), copied = sandbox.appending(path: "temporary-size")
        let original = Data(repeating: 42, count: 256 * 1_024 + 1), changed = Data(repeating: 43, count: original.count + 2)
        try original.write(to: source); try changed.write(to: protected)
        let fifoWriter: FileHandle?
        if replacement == "fifo" {
            try #require(mkfifo(fifo.path, 0o600) == 0)
            let descriptor = Darwin.open(fifo.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
            try #require(descriptor >= 0)
            fifoWriter = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try fifoWriter?.write(contentsOf: Data("FIFO must not become an attachment".utf8))
        } else { fifoWriter = nil }
        defer { try? fifoWriter?.close() }
        let point: AttachmentStoreFaultPoint = afterOpen ? .afterSourceFileOpen : .beforeSourceFileOpen
        let store = AttachmentStore(rootURL: root, faultInjector: { event in
            // Keep a peer until the old blocking open has returned, then EOF
            // makes the red control safe to run without a hanging FIFO read.
            if event == .afterSourceFileOpen { try fifoWriter?.close() }
            if event == .beforeTemporaryCleanup {
                let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .filter { $0.lastPathComponent.hasPrefix(".ingest-") }
                try #require(files.count == 1)
                var info = stat(); try #require(lstat(files[0].path, &info) == 0)
                try String(info.st_size).write(to: copied, atomically: true, encoding: .utf8)
            }
            guard event == point else { return }
            if replacement != "none" {
                try FileManager.default.moveItem(at: source, to: retained)
                if replacement == "regular" || replacement == "denied" {
                    try changed.write(to: source)
                    if replacement == "denied" { try #require(chmod(source.path, 0) == 0) }
                } else if replacement == "link" || replacement == "dangling-link" {
                    try FileManager.default.createSymbolicLink(at: source, withDestinationURL: replacement == "link" ? protected : absent)
                } else if replacement == "directory" {
                    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
                    try changed.write(to: source.appending(path: "keep"))
                } else if replacement == "fifo" { try FileManager.default.moveItem(at: fifo, to: source) }
                else if replacement == "oversized" {
                    try Data().write(to: source)
                    let handle = try FileHandle(forWritingTo: source); defer { try? handle.close() }
                    try handle.truncate(atOffset: UInt64(AttachmentLimits.regularBytes + 1))
                }
            }
            if replacement != "missing" {
                var info = stat(); try #require(lstat(source.path, &info) == 0)
                try "\(info.st_mode):\(info.st_ino):\(info.st_size)".write(to: marker, atomically: true, encoding: .utf8)
            }
        })
        let succeeds = afterOpen || ["none", "regular"].contains(replacement)
        do {
            let metadata = try await store.ingest(fileURL: source)
            #expect(succeeds)
            if succeeds {
                let expected = !afterOpen && replacement == "regular" ? changed : original
                #expect(metadata.id == SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined())
                #expect(metadata.byteCount == Int64(expected.count))
                #expect(metadata.filename == "source.txt" && metadata.mimeType == "text/plain")
                #expect(try await store.data(for: metadata) == expected)
            }
        } catch {
            #expect(!succeeds)
            if ["link", "dangling-link", "directory", "fifo"].contains(replacement) {
                #expect(error as? AttachmentStoreError == .notRegularFile)
            } else if replacement == "missing" || replacement == "denied" {
                #expect((error as? POSIXError)?.code == (replacement == "missing" ? .ENOENT : .EACCES))
            } else if replacement == "oversized" {
                #expect(error as? AttachmentStoreError == .tooLarge(filename: "source.txt", limitBytes: AttachmentLimits.regularBytes))
            } else { Issue.record("Unexpected source failure: \(error)") }
        }
        if !succeeds {
            #expect(try String(contentsOf: copied, encoding: .utf8) == "0")
            #expect(try await store.inventory().active.isEmpty)
        }
        #expect(try await store.inventory().temporaryFiles.isEmpty)
        #expect(try Data(contentsOf: protected) == changed)
        #expect(transferFileIdentity(absent) == nil)
        if replacement == "missing" { #expect(transferFileIdentity(source) == nil) }
        else { #expect(transferFileIdentity(source) == (try String(contentsOf: marker, encoding: .utf8))) }
        if replacement != "none" { #expect(try Data(contentsOf: retained) == original) }
        if replacement == "denied" { try #require(chmod(source.path, 0o600) == 0) }
        if replacement != "none" && replacement != "missing" { try FileManager.default.removeItem(at: source) }
        if replacement != "none" { try FileManager.default.moveItem(at: retained, to: source) }
        let retry = try await AttachmentStore(rootURL: root).ingest(fileURL: source)
        #expect(try await store.data(for: retry) == original)
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["data", "file", "prepared"], [
        "installed", "before-write", "before-install"
    ].flatMap { outcome in
        ["none", "own-hardlink", "replaced-valid", "replaced-corrupt", "link", "dangling-link", "missing", "directory", "fifo"]
            .map { (outcome, $0) }
    })
    func ingestCleanupPreservesForeignTemporaryEntries(entry: String, scenario: (String, String)) async throws {
        let (outcome, replacement) = scenario
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-owned-cleanup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let root = sandbox.appending(path: "blobs"), source = sandbox.appending(path: "source.txt")
        let protected = sandbox.appending(path: "protected"), retained = sandbox.appending(path: "retained")
        let absent = sandbox.appending(path: "absent"), marker = sandbox.appending(path: "cleanup-name")
        let identity = sandbox.appending(path: "replacement-identity")
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1), changed = Data(repeating: 43, count: bytes.count)
        try bytes.write(to: source); try bytes.write(to: protected)
        let store = AttachmentStore(rootURL: root, faultInjector: { point in
            if (outcome == "before-write" && point == .afterTemporaryFileCreation)
                || (outcome == "before-install" && point == .beforeTemporaryInstall) {
                throw AttachmentIngestFailure.interrupted
            }
            guard point == .beforeTemporaryCleanup else { return }
            let candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".ingest-") }
            try #require(candidates.count == 1)
            let target = candidates[0]
            try target.lastPathComponent.write(to: marker, atomically: true, encoding: .utf8)
            if replacement != "none" {
                try FileManager.default.moveItem(at: target, to: retained)
                if replacement == "own-hardlink" { try #require(link(retained.path, target.path) == 0) }
                else if replacement == "replaced-valid" { try bytes.write(to: target) }
                else if replacement == "replaced-corrupt" { try changed.write(to: target) }
                else if replacement == "link" || replacement == "dangling-link" {
                    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: replacement == "link" ? protected : absent)
                } else if replacement == "directory" {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                    try bytes.write(to: target.appending(path: "keep"))
                } else if replacement == "fifo" { try #require(mkfifo(target.path, 0o600) == 0) }
            }
            if replacement != "missing" {
                var info = stat(); try #require(lstat(target.path, &info) == 0)
                try "\(info.st_mode):\(info.st_ino):\(info.st_size)".write(to: identity, atomically: true, encoding: .utf8)
            }
        })
        do {
            let metadata: AttachmentMetadata
            if entry == "data" { metadata = try await store.ingest(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { metadata = try await store.ingest(fileURL: source, declaredMIMEType: "text/plain") }
            else { metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt"), createdAt: .now) }
            #expect(outcome == "installed")
            #expect(try await store.data(for: metadata) == bytes)
        } catch {
            #expect(outcome != "installed")
            #expect(error is AttachmentIngestFailure)
        }
        let name = try String(contentsOf: marker, encoding: .utf8), target = root.appending(path: name)
        let foreign = !["none", "own-hardlink", "missing"].contains(replacement)
        if foreign {
            let expected = try String(contentsOf: identity, encoding: .utf8)
            #expect(transferFileIdentity(target) == expected)
            if transferFileIdentity(target) != nil {
                if replacement == "replaced-valid" { #expect(try Data(contentsOf: target) == bytes) }
                else if replacement == "replaced-corrupt" { #expect(try Data(contentsOf: target) == changed) }
                else if replacement == "link" || replacement == "dangling-link" {
                    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.path) == (replacement == "link" ? protected : absent).path)
                } else if replacement == "directory" { #expect(try Data(contentsOf: target.appending(path: "keep")) == bytes) }
            }
            // Only the test removes the preserved replacement, after assertions.
            if transferFileIdentity(target) != nil { try FileManager.default.removeItem(at: target) }
        } else { #expect(transferFileIdentity(target) == nil) }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: protected) == bytes)
        #expect(transferFileIdentity(absent) == nil)
        if replacement != "none" {
            #expect(try Data(contentsOf: retained) == (outcome == "before-write" ? Data() : bytes))
        }
        let recovered = AttachmentStore(rootURL: root)
        #expect(try await recovered.inventory().active.isEmpty == (outcome != "installed"))
        let retry = try await recovered.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"), createdAt: .now)
        #expect(try await recovered.data(for: retry) == bytes)
        #expect(try await recovered.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["none", "replaced-valid", "replaced-corrupt", "inplace-corrupt", "truncated", "link", "missing", "directory", "fifo"])
    func installationRequiresItsOwnVerifiedTemporary(entry: String, replacement: String) async throws {
        try await verifyTemporarySubstitution(entry: entry, replacement: replacement, afterInstallation: false)
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["none", "inplace-corrupt", "replaced-valid", "replaced-corrupt", "link", "directory"])
    func installationRechecksPublishedIdentityAndContent(entry: String, replacement: String) async throws {
        try await verifyTemporarySubstitution(entry: entry, replacement: replacement, afterInstallation: true)
    }

    private func verifyTemporarySubstitution(entry: String, replacement: String, afterInstallation: Bool) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-temp-identity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let root = sandbox.appending(path: "blobs"), source = sandbox.appending(path: "source.txt")
        let protected = sandbox.appending(path: "protected"), retained = sandbox.appending(path: "retained")
        let marker = sandbox.appending(path: "replacement-identity")
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1), changed = Data(repeating: 43, count: 256 * 1_024 + 1)
        try bytes.write(to: source); try bytes.write(to: protected)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let destination = root.appending(path: String(id.prefix(2))).appending(path: id)
        let point: AttachmentStoreFaultPoint = afterInstallation ? .afterCASInstallation : .beforeCASInstallation
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == point, replacement != "none" else { return }
            let candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".ingest-") }
            try #require(candidates.count == 1)
            let target = afterInstallation ? destination : candidates[0]
            if replacement == "inplace-corrupt" || replacement == "truncated" {
                let handle = try FileHandle(forWritingTo: target); defer { try? handle.close() }
                if replacement == "truncated" { try handle.truncate(atOffset: 3) }
                else { try handle.write(contentsOf: changed) }
                try handle.synchronize()
            } else {
                try FileManager.default.moveItem(at: target, to: retained)
                if replacement == "replaced-valid" { try bytes.write(to: target) }
                else if replacement == "replaced-corrupt" { try changed.write(to: target) }
                else if replacement == "link" { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: protected) }
                else if replacement == "directory" {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                    try bytes.write(to: target.appending(path: "keep"))
                } else if replacement == "fifo" { try #require(mkfifo(target.path, 0o600) == 0) }
            }
            if replacement != "missing" {
                var info = stat(); try #require(lstat(target.path, &info) == 0)
                try "\(info.st_mode):\(info.st_ino):\(info.st_size)".write(to: marker, atomically: true, encoding: .utf8)
            }
        })
        do {
            let metadata: AttachmentMetadata
            if entry == "data" { metadata = try await store.ingest(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { metadata = try await store.ingest(fileURL: source, declaredMIMEType: "text/plain") }
            else { metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt"), createdAt: .now) }
            #expect(replacement == "none")
            if replacement == "none" { #expect(try await store.data(for: metadata) == bytes) }
        } catch {
            #expect(replacement != "none")
            #expect(error as? AttachmentStoreError == (replacement == "missing" ? .missing(id) : .corrupt(id)))
        }
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try Data(contentsOf: protected) == bytes)
        var info = stat()
        if !afterInstallation && replacement != "none" { #expect(lstat(destination.path, &info) != 0) }
        if afterInstallation && replacement != "none" {
            let identity = try String(contentsOf: marker, encoding: .utf8)
            #expect(transferFileIdentity(destination) == identity)
            if replacement == "directory" { #expect(try Data(contentsOf: destination.appending(path: "keep")) == bytes) }
        }
        let temporary = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".ingest-") }
        let foreignTemporary = !afterInstallation && ["replaced-valid", "replaced-corrupt", "link", "directory", "fifo"].contains(replacement)
        #expect(temporary.count == (foreignTemporary ? 1 : 0))
        if foreignTemporary, let file = temporary.first {
            #expect(transferFileIdentity(file) == (try String(contentsOf: marker, encoding: .utf8)))
        }
        for file in temporary { try FileManager.default.removeItem(at: file) }
        if replacement != "none", lstat(destination.path, &info) == 0 {
            try FileManager.default.removeItem(at: destination)
        }
        let recovered = AttachmentStore(rootURL: root)
        let metadata = try await recovered.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"), createdAt: .now)
        #expect(try await recovered.data(for: metadata) == bytes)
        #expect(try await recovered.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["active-root", "quarantine-root", "quarantine", "active-shard", "quarantine-shard"], [false, true])
    func inventoryStaysInPinnedDirectories(boundary: String, replaceWithLink: Bool) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "inventory-pinned-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside"), retained = sandbox.appending(path: "retained")
        let bytes = Data("Original inventory bytes".utf8), quarantined = boundary.hasPrefix("quarantine")
        let initial = AttachmentStore(rootURL: root)
        let metadata = try await initial.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "keep.txt"), createdAt: .now)
        let prefix = String(metadata.id.prefix(2)), activeShard = root.appending(path: prefix)
        if quarantined {
            try await initial.quarantine(id: metadata.id)
            try FileManager.default.removeItem(at: activeShard)
        }
        let parent = quarantined ? root.appending(path: "quarantine") : root
        let shard = parent.appending(path: prefix), name = ".ingest-keep"
        try bytes.write(to: root.appending(path: name))
        let fakeID = prefix + String(repeating: "f", count: 62)
        let outsideLeaf: URL
        let target: URL
        let point: AttachmentStoreFaultPoint
        if boundary.hasSuffix("root") {
            target = root; point = .beforeInventoryRootListing
            outsideLeaf = (quarantined ? outside.appending(path: "quarantine") : outside).appending(path: prefix).appending(path: fakeID)
        } else if boundary == "quarantine" {
            target = parent; point = .beforeInventoryQuarantineListing
            outsideLeaf = outside.appending(path: prefix).appending(path: fakeID)
        } else {
            target = shard; point = .beforeInventoryShardListing
            outsideLeaf = outside.appending(path: fakeID)
        }
        try FileManager.default.createDirectory(at: outsideLeaf.deletingLastPathComponent(), withIntermediateDirectories: true)
        let protected = Data("External bytes must not be inventoried".utf8)
        try protected.write(to: outsideLeaf)
        try protected.write(to: outside.appending(path: ".ingest-outside"))
        let outsideNames = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
        let marker = sandbox.appending(path: "swapped")
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == point, !FileManager.default.fileExists(atPath: marker.path) else { return }
            try Data().write(to: marker)
            try FileManager.default.moveItem(at: target, to: retained)
            if replaceWithLink { try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside) }
        })
        do {
            let inventory = try await store.inventory()
            #expect(inventory.active == (quarantined ? [:] : [metadata.id: Int64(bytes.count)]))
            #expect(inventory.quarantined == (quarantined ? [metadata.id: Int64(bytes.count)] : [:]))
            #expect(inventory.temporaryFiles.map(\.lastPathComponent) == [name])
        } catch { Issue.record("Inventory reopened a replaced directory pathname: \(error)") }
        #expect(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted() == outsideNames)
        #expect(try Data(contentsOf: outsideLeaf) == protected)
        if replaceWithLink { try FileManager.default.removeItem(at: target) }
        try FileManager.default.moveItem(at: retained, to: target)
        let reopened = AttachmentStore(rootURL: root)
        #expect(try await reopened.inventory().active == (quarantined ? [:] : [metadata.id: Int64(bytes.count)]))
        #expect(try await reopened.inventory().quarantined == (quarantined ? [metadata.id: Int64(bytes.count)] : [:]))
        if quarantined { try await reopened.restore(id: metadata.id) }
        #expect(try await reopened.data(for: metadata) == bytes)
        #expect(try await reopened.removeTemporaryFile(root.appending(path: name)))
    }

    @Test(arguments: [false, true], ["missing", "link", "directory", "fifo", "access-denied"])
    func inventoryStatsCurrentLeavesWithoutFollowingLinks(quarantined: Bool, replacement: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "inventory-leaf-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), bytes = Data("Inventory must inspect the current direct leaf".utf8)
        let initial = AttachmentStore(rootURL: root)
        let metadata = try await initial.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "keep.txt"), createdAt: .now)
        if quarantined { try await initial.quarantine(id: metadata.id) }
        let parent = quarantined ? root.appending(path: "quarantine") : root
        let shard = parent.appending(path: String(metadata.id.prefix(2))), leaf = shard.appending(path: metadata.id)
        let outside = sandbox.appending(path: "protected"); try bytes.write(to: outside)
        let marker = sandbox.appending(path: "changed")
        defer { chmod(shard.path, 0o700) }
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == .beforeInventoryEntryStat, !FileManager.default.fileExists(atPath: marker.path) else { return }
            try Data().write(to: marker)
            if replacement == "access-denied" { try #require(chmod(shard.path, 0) == 0); return }
            try FileManager.default.removeItem(at: leaf)
            if replacement == "link" { try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: outside) }
            else if replacement == "directory" { try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: false) }
            else if replacement == "fifo" { try #require(mkfifo(leaf.path, 0o600) == 0) }
        })
        let rejects = replacement == "link" || replacement == "access-denied"
        do {
            let inventory = try await store.inventory()
            #expect(!rejects)
            #expect(inventory.active.isEmpty && inventory.quarantined.isEmpty)
        } catch {
            #expect(rejects)
            if replacement == "link" { #expect(error as? AttachmentStoreError == .corrupt(metadata.id)) }
            else { #expect((error as? POSIXError)?.code == .EACCES) }
        }
        if replacement == "access-denied" { try #require(chmod(shard.path, 0o700) == 0) }
        #expect(try Data(contentsOf: outside) == bytes)
        if replacement != "missing" { try FileManager.default.removeItem(at: leaf) }
        try bytes.write(to: leaf)
        let recovered = AttachmentStore(rootURL: root)
        #expect(try await recovered.inventory().active == (quarantined ? [:] : [metadata.id: Int64(bytes.count)]))
        #expect(try await recovered.inventory().quarantined == (quarantined ? [metadata.id: Int64(bytes.count)] : [:]))
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["creation-moved", "creation-link", "install-moved", "install-link"])
    func ingestTemporaryWritesStayInPinnedRoot(entry: String, transition: String) async throws {
        let point: AttachmentStoreFaultPoint = transition.hasPrefix("creation") ? .beforeTemporaryCreation : .beforeTemporaryInstall
        let replaceWithLink = transition.hasSuffix("link")
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-pinned-write-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), retained = sandbox.appending(path: "retained"), outside = sandbox.appending(path: "outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1), protected = outside.appending(path: "keep")
        try bytes.write(to: protected)
        let source = sandbox.appending(path: "source.txt"); try bytes.write(to: source)
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == point else { return }
            try FileManager.default.moveItem(at: root, to: retained)
            if replaceWithLink { try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside) }
        })
        var metadata: AttachmentMetadata?
        do {
            if entry == "data" { metadata = try await store.ingest(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { metadata = try await store.ingest(fileURL: source, declaredMIMEType: "text/plain") }
            else { metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt"), createdAt: .now) }
        } catch { Issue.record("Pinned ingest failed after root pathname replacement: \(error)") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["keep"])
        #expect(try Data(contentsOf: protected) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: retained.path).allSatisfy { !$0.hasPrefix(".ingest-") })
        if let metadata {
            #expect(try await AttachmentStore(rootURL: retained).data(for: metadata) == bytes)
        }
        if replaceWithLink { try FileManager.default.removeItem(at: root) }
        try FileManager.default.moveItem(at: retained, to: root)
        let recovered = AttachmentStore(rootURL: root)
        let retry = try await recovered.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"), createdAt: .now)
        #expect(try await recovered.data(for: retry) == bytes)
        #expect(try await recovered.inventory().active == [retry.id: Int64(bytes.count)])
    }

    @Test(arguments: [0, 256 * 1_024 + 1])
    func dataTemporaryProtectionMatchesFoundation(byteCount: Int) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-protection-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let bytes = Data(repeating: 42, count: byteCount), baseline = sandbox.appending(path: "foundation")
        try bytes.write(to: baseline, options: [.atomic, .completeFileProtectionUnlessOpen])
        let baselineFD = Darwin.open(baseline.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(baselineFD >= 0); defer { Darwin.close(baselineFD) }
        let protection = fcntl(baselineFD, F_GETPROTECTIONCLASS)
        try #require(protection >= 0)
        let root = sandbox.appending(path: "blobs"), store = AttachmentStore(rootURL: root)
        let metadata = try await store.ingest(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain")
        let active = root.appending(path: String(metadata.id.prefix(2))).appending(path: metadata.id)
        let descriptor = Darwin.open(active.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0); defer { Darwin.close(descriptor) }
        #expect(fcntl(descriptor, F_GETPROTECTIONCLASS) == protection)
        #expect(try await store.data(for: metadata) == bytes)
        #expect(try await store.inventory().temporaryFiles.isEmpty)
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["valid", "same-size", "truncated", "blob-link", "dangling-link", "shard-link", "directory", "fifo", "access-denied"])
    func ingestValidatesExistingCASBeforeReusingIt(entry: String, replacement: String) async throws {
        try await verifyIngestDestination(entry: entry, replacement: replacement, racing: false)
    }

    @Test(arguments: ["data", "file", "prepared"],
        ["none", "valid", "same-size", "truncated", "blob-link", "dangling-link", "directory", "fifo", "access-denied"])
    func ingestValidatesConcurrentInstallationWinner(entry: String, replacement: String) async throws {
        try await verifyIngestDestination(entry: entry, replacement: replacement, racing: true)
    }

    private func verifyIngestDestination(entry: String, replacement: String, racing: Bool) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-destination-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside")
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let shard = root.appending(path: String(id.prefix(2))), destination = shard.appending(path: id)
        try FileManager.default.createDirectory(at: shard, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let protected = outside.appending(path: id); try bytes.write(to: protected)
        let source = sandbox.appending(path: "source.txt"); try bytes.write(to: source)
        let winnerRecord = sandbox.appending(path: "winner-identity.txt")
        @Sendable func installWinner() throws {
            if replacement == "none" { return }
            if replacement == "shard-link" {
                try FileManager.default.removeItem(at: shard)
                try FileManager.default.createSymbolicLink(at: shard, withDestinationURL: outside)
            } else if replacement == "blob-link" || replacement == "dangling-link" {
                try FileManager.default.createSymbolicLink(at: destination,
                    withDestinationURL: replacement == "blob-link" ? protected : outside.appending(path: "missing"))
            } else if replacement == "directory" {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                try bytes.write(to: destination.appending(path: "keep"))
            } else if replacement == "fifo" { try #require(mkfifo(destination.path, 0o600) == 0) }
            else {
                let contents = replacement == "same-size" ? Data(repeating: 43, count: bytes.count)
                    : replacement == "truncated" ? bytes.dropLast() : bytes
                try Data(contents).write(to: destination)
                if replacement == "access-denied" { try #require(chmod(destination.path, 0) == 0) }
            }
            var info = stat()
            try #require(lstat(destination.path, &info) == 0)
            try "\(info.st_mode):\(info.st_ino):\(info.st_size)".write(to: winnerRecord, atomically: true, encoding: .utf8)
        }
        if !racing { try installWinner() }
        defer { if replacement == "access-denied" { chmod(destination.path, 0o600) } }
        let store = AttachmentStore(rootURL: root, faultInjector: {
            if racing, $0 == .beforeCASInstallation { try installWinner() }
        })
        let accepts = replacement == "valid" || replacement == "none"
        do {
            let metadata: AttachmentMetadata
            if entry == "data" { metadata = try await store.ingest(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            else if entry == "file" { metadata = try await store.ingest(fileURL: source, declaredMIMEType: "text/plain") }
            else { metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt"), createdAt: .now) }
            #expect(accepts)
            if accepts {
                #expect(metadata.id == id && metadata.byteCount == bytes.count)
                #expect(try await store.data(for: metadata) == bytes)
            }
        } catch {
            #expect(!accepts)
            if replacement == "access-denied" { #expect((error as? POSIXError)?.code == .EACCES) }
            else { #expect(error is AttachmentStoreError) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasPrefix(".ingest-") })
        if let winnerIdentity = try? String(contentsOf: winnerRecord, encoding: .utf8) {
            #expect(transferFileIdentity(destination) == winnerIdentity)
        }
        #expect((try? Data(contentsOf: protected)) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == [id])
        if replacement == "access-denied" { try #require(chmod(destination.path, 0o600) == 0) }
        if accepts || replacement == "access-denied" { #expect((try? Data(contentsOf: destination)) == bytes) }
        else if replacement == "same-size" { #expect((try? Data(contentsOf: destination)) == Data(repeating: 43, count: bytes.count)) }
        else if replacement == "truncated" { #expect((try? Data(contentsOf: destination)) == bytes.dropLast()) }
        else if replacement == "directory" { #expect((try? Data(contentsOf: destination.appending(path: "keep"))) == bytes) }
    }

    @Test(arguments: ["data", "file", "prepared"], [false, true])
    func temporaryCleanupWaitsForIngestInstallation(entry: String, fail: Bool) async throws {
        try await verifyTemporaryIngestOwnership(entry: entry, fail: fail, point: .beforeTemporaryInstall)
    }

    @Test(arguments: ["file", "prepared"], [false, true])
    func temporaryCleanupWaitsForAnOpenIngestWriter(entry: String, fail: Bool) async throws {
        try await verifyTemporaryIngestOwnership(entry: entry, fail: fail, point: .afterTemporaryFileCreation)
    }

    private func verifyTemporaryIngestOwnership(entry: String, fail: Bool, point: AttachmentStoreFaultPoint) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "ingest-cleanup-overlap-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), hold = AttachmentIngestHold(point: point, fail: fail)
        defer { hold.release() }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let bytes = Data(repeating: 42, count: 256 * 1_024 + 1), source = sandbox.appending(path: "source.txt")
        try bytes.write(to: source)
        let store = AttachmentStore(rootURL: root, faultInjector: { try hold.inject($0) })
        let references = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "index.sqlite"))
        let lifecycle = AttachmentLifecycle(store: store, references: references)
        let peer = AttachmentFileProbe(), cleaner = AttachmentStore(rootURL: root, faultInjector: { peer.inject($0) })
        let writing = Task {
            if entry == "data" { return try await lifecycle.stage(data: bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            if entry == "file" { return try await lifecycle.stage(fileURL: source, declaredMIMEType: "text/plain") }
            return try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "prepared.txt"))
        }
        try await waitForFileProbe { hold.hasEntered }
        let temporaryFiles = try await cleaner.inventory().temporaryFiles
        try #require(temporaryFiles.count == 1)
        let temporary = try #require(temporaryFiles.first)
        let cleanup = Task {
            defer { peer.finish() }
            return try await cleaner.removeTemporaryFile(temporary)
        }
        try await expectFileOperationWaits(peer)
        #expect(FileManager.default.fileExists(atPath: temporary.path))
        #expect(try await references.uploads().isEmpty)
        hold.release()
        var upload: StagedAttachment?
        do {
            upload = try await writing.value
            #expect(!fail)
        } catch {
            #expect(fail)
            #expect(error is AttachmentIngestFailure)
        }
        #expect(try await cleanup.value == false)
        #expect(try await cleaner.inventory().temporaryFiles.isEmpty)
        let reopened = try AttachmentReferenceRepository(databaseURL: sandbox.appending(path: "index.sqlite"))
        if fail {
            #expect(try await reopened.uploads().isEmpty)
            #expect(try await reopened.usage() == .init(activeBytes: 0, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 0))
            upload = try await lifecycle.stage(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "retry.txt"))
        }
        if let upload {
            let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
            #expect(try await reopened.uploads().map(\.token) == [upload.id])
            _ = try await lifecycle.commit(upload, to: owner)
            #expect(try await lifecycle.data(for: upload.metadata, owner: owner) == bytes)
            #expect(try await reopened.uploads().isEmpty)
            #expect(try await reopened.referenceCount(blobID: upload.metadata.id) == 1)
            #expect(try await reopened.usage() == .init(activeBytes: Int64(bytes.count), quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 1))
        }
    }

    @Test(arguments: [AttachmentStoreFaultPoint.beforeTemporaryFileOpen, .beforeTemporaryFileUnlink], [false, true])
    func temporaryCleanupPinsItsOriginalRoot(point: AttachmentStoreFaultPoint, replaceWithLink: Bool) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "temporary-root-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), retained = sandbox.appending(path: "retained"), outside = sandbox.appending(path: "outside")
        for path in [root, outside] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let name = ".ingest-data-stale", temporary = root.appending(path: name), outsideFile = outside.appending(path: name)
        let original = Data("Only this original CAS temporary leaf may be removed".utf8), protected = Data("A substituted root must never redirect deletion here".utf8)
        try original.write(to: temporary); try protected.write(to: outsideFile)
        let store = AttachmentStore(rootURL: root, faultInjector: {
            guard $0 == point else { return }
            try FileManager.default.moveItem(at: root, to: retained)
            if replaceWithLink { try FileManager.default.createSymbolicLink(at: root, withDestinationURL: outside) }
        })
        let candidates = try await store.inventory().temporaryFiles
        try #require(candidates.count == 1)
        do {
            try await store.removeTemporaryFile(candidates[0])
            #expect(point == .beforeTemporaryFileUnlink || !replaceWithLink)
        } catch {
            #expect(point == .beforeTemporaryFileOpen && replaceWithLink)
            #expect(error as? AttachmentStoreError == .corrupt("unsafe-temporary-path"))
        }
        #expect((try? Data(contentsOf: outsideFile)) == protected)
        let originalLeaf = retained.appending(path: name)
        #expect(FileManager.default.fileExists(atPath: originalLeaf.path) == (point == .beforeTemporaryFileOpen))
        if point == .beforeTemporaryFileOpen { #expect((try? Data(contentsOf: originalLeaf)) == original) }
        if replaceWithLink { try FileManager.default.removeItem(at: root) }
        try FileManager.default.moveItem(at: retained, to: root)
        try await AttachmentStore(rootURL: root).removeTemporaryFile(temporary)
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
    }

    @Test(arguments: [".ingest-copy", ".ingest-data-copy", ".ingest-publication-copy"],
        ["file", "link", "dangling-link", "directory", "nested", "sibling", "missing", "root-missing", "access-denied"])
    func temporaryCleanupOnlyRemovesDirectLeaves(name: String, replacement: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "temporary-leaf-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside")
        for path in [root, outside] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let protected = outside.appending(path: "protected"), bytes = Data("Outside and nested entries must survive cleanup".utf8)
        try bytes.write(to: protected)
        let target = replacement == "nested" ? root.appending(path: "nested").appending(path: name)
            : replacement == "sibling" ? sandbox.appending(path: "blobs-other").appending(path: name) : root.appending(path: name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if replacement == "directory" {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try bytes.write(to: target.appending(path: "keep"))
        } else if replacement == "link" || replacement == "dangling-link" {
            try FileManager.default.createSymbolicLink(at: target,
                withDestinationURL: replacement == "link" ? protected : outside.appending(path: "missing"))
        } else if replacement != "missing" { try bytes.write(to: target) }
        if replacement == "root-missing" { try FileManager.default.removeItem(at: root) }
        defer { chmod(root.path, 0o700) }
        if replacement == "access-denied" { try #require(chmod(root.path, 0o500) == 0) }
        let rejects = ["directory", "nested", "sibling", "access-denied"].contains(replacement)
        do {
            try await AttachmentStore(rootURL: root).removeTemporaryFile(target)
            #expect(!rejects)
        } catch {
            #expect(rejects)
            if replacement == "access-denied" { #expect((error as? POSIXError)?.code == .EACCES) }
            else { #expect(error as? AttachmentStoreError == .corrupt("unsafe-temporary-path")) }
        }
        if replacement == "access-denied" { try #require(chmod(root.path, 0o700) == 0) }
        #expect((try? Data(contentsOf: protected)) == bytes)
        var info = stat()
        #expect((lstat(target.path, &info) == 0) == rejects)
        if replacement == "directory" { #expect((try? Data(contentsOf: target.appending(path: "keep"))) == bytes) }
        else if rejects { #expect((try? Data(contentsOf: target)) == bytes) }
    }

    @Test(arguments: [false, true], ["parent", "root", "shard", "blob"])
    func presenceChecksPreserveAccessErrors(quarantined: Bool, boundary: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: "attachment-presence-access-\(UUID())")
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let parent = sandbox.appending(path: "parent"), root = parent.appending(path: "blobs")
        let store = AttachmentStore(rootURL: root), bytes = Data("Presence requires a successful metadata lookup".utf8)
        let metadata = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: bytes, filename: "report.txt"), createdAt: .now)
        if quarantined { try await store.quarantine(id: metadata.id) }
        let location = quarantined ? root.appending(path: "quarantine") : root
        let shard = location.appending(path: String(metadata.id.prefix(2))), blob = shard.appending(path: metadata.id)
        let target = boundary == "parent" ? parent : boundary == "root" ? root : boundary == "shard" ? shard : blob
        let before = try await store.inventory()
        defer { chmod(target.path, boundary == "blob" ? 0o600 : 0o700) }
        try #require(chmod(target.path, 0) == 0)
        do {
            let exists = quarantined ? try await store.containsQuarantined(id: metadata.id) : try await store.containsActive(id: metadata.id)
            #expect(boundary == "blob") // stat does not require permission to read the leaf's bytes.
            #expect(exists)
        } catch {
            #expect(boundary != "blob")
            #expect((error as? POSIXError)?.code == .EACCES)
        }
        try #require(chmod(target.path, boundary == "blob" ? 0o600 : 0o700) == 0)
        #expect(try await store.inventory() == before)
        if quarantined { try await store.restore(id: metadata.id) }
        #expect(try await store.containsActive(id: metadata.id))
        #expect(try await store.data(for: metadata) == bytes)
    }

    @Test(arguments: ["remove-add", "add-remove"], [false, true])
    func twoSwiftProcessesReplayLifecycleTransitions(direction: String, terminateHolder: Bool) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), database = f.sandbox.appending(path: "index.sqlite")
        let references = try AttachmentReferenceRepository(databaseURL: database)
        let lifecycle = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references,
            configuration: .init(quarantineGracePeriod: 60, stagedUploadLifetime: 600), clock: { now })
        let original = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let replacement = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        if direction == "remove-add" {
            try await lifecycle.addReference(f.metadata, owner: original)
            try FileManager.default.copyItem(at: f.active, to: f.quarantine)
        } else { #expect(try await references.recordUnindexedBlob(id: f.metadata.id, byteCount: f.metadata.byteCount, at: now)) }
        let output = try processEvidenceDirectory(f.sandbox, name: direction + (terminateHolder ? "-terminated" : "-released"))
        let a = AttachmentProcessRequest(root: f.root, database: database, directory: output.appending(path: "holder"),
            operation: direction == "remove-add" ? "remove" : "add", pause: "duplicate", metadata: f.metadata,
            owner: original, bytes: f.bytes, now: now)
        var b = AttachmentProcessRequest(root: f.root, database: database, directory: output.appending(path: "peer"),
            operation: direction == "remove-add" ? "add" : "remove", metadata: f.metadata,
            owner: direction == "remove-add" ? replacement : original, bytes: f.bytes, now: now.addingTimeInterval(1))
        if ProcessInfo.processInfo.environment["FILICON_PROCESS_ISOLATE_INDEX"] == "1" {
            b.database = f.sandbox.appending(path: "isolated.sqlite")
        }
        let holder = try AttachmentLifecycleChild(a); defer { holder.stop() }
        let peer = try AttachmentLifecycleChild(b); defer { peer.stop() }
        #expect(holder.process.processIdentifier != peer.process.processIdentifier)
        #expect(holder.process.processIdentifier != ProcessInfo.processInfo.processIdentifier)
        #expect(peer.process.processIdentifier != ProcessInfo.processInfo.processIdentifier)
        try await attachmentProcessWait(a.directory, "ready"); try await attachmentProcessWait(b.directory, "ready")
        try holder.signal("start")
        try await attachmentProcessWait(a.directory, "held-root")
        try peer.signal("start")
        try await attachmentProcessWait(b.directory, "attempted-file")
        try await expectLifecycleChildWaits(peer)
        #expect(try await references.referenceCount(blobID: f.metadata.id) == 0)
        #expect(try await references.blob(id: f.metadata.id)?.state == .quarantinePending)
        if terminateHolder { holder.stop(); _ = try await holder.finish(success: false) }
        else { try holder.signal("release"); _ = try await holder.finish() }
        _ = try await peer.finish()
        #expect(b.database == database)
        #expect(try await references.uploads().isEmpty)
        if direction == "remove-add" {
            #expect(try await references.isReferenced(blobID: f.metadata.id, owner: replacement))
            #expect(try await references.referenceCount(blobID: f.metadata.id) == 1)
            #expect(try await references.blob(id: f.metadata.id)?.state == .active)
            #expect((try? await lifecycle.data(for: f.metadata, owner: replacement)) == f.bytes)
            #expect(!FileManager.default.fileExists(atPath: f.quarantine.path))
            #expect(try await references.usage() == .init(activeBytes: f.metadata.byteCount, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 1))
        } else {
            let removedAt = now.addingTimeInterval(1)
            #expect(try await references.referenceCount(blobID: f.metadata.id) == 0)
            #expect(try await references.blob(id: f.metadata.id)?.state == .quarantined)
            #expect(try await references.blob(id: f.metadata.id)?.quarantineAt == removedAt)
            #expect((try? Data(contentsOf: f.quarantine)) == f.bytes)
            #expect(!FileManager.default.fileExists(atPath: f.active.path))
            #expect(try await references.usage() == .init(activeBytes: 0, quarantinedBytes: f.metadata.byteCount, stagedBytes: 0, uniqueBlobCount: 1))
            let early = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references,
                configuration: .init(quarantineGracePeriod: 60), clock: { removedAt.addingTimeInterval(59) })
            let late = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references,
                configuration: .init(quarantineGracePeriod: 60), clock: { removedAt.addingTimeInterval(61) })
            #expect(try await early.collectGarbage().deleted == 0)
            #expect(try await late.collectGarbage().deleted == 1)
            #expect(try await references.blob(id: f.metadata.id) == nil)
            #expect(!FileManager.default.fileExists(atPath: f.quarantine.path))
        }
        try JSONEncoder().encode(try await references.usage()).write(to: output.appending(path: "final-usage.json"), options: .atomic)
    }

    @Test(arguments: ["stage-data", "stage-file", "stage-prepared"])
    func twoSwiftProcessesCoordinateGarbageCollectionAndAdmission(entry: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), database = f.sandbox.appending(path: "index.sqlite")
        let references = try AttachmentReferenceRepository(databaseURL: database)
        let lifecycle = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references, clock: { now })
        let upload = try await lifecycle.stage(data: f.bytes, filename: f.metadata.filename, declaredMIMEType: f.metadata.mimeType)
        try await lifecycle.abort(upload)
        try f.bytes.write(to: f.sandbox.appending(path: "source.txt"))
        let owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let output = try processEvidenceDirectory(f.sandbox, name: "garbage-" + entry)
        let a = AttachmentProcessRequest(root: f.root, database: database, directory: output.appending(path: "holder"), operation: "garbage",
            pause: "garbage", metadata: f.metadata, owner: owner, bytes: f.bytes, now: now.addingTimeInterval(61))
        let b = AttachmentProcessRequest(root: f.root, database: database, directory: output.appending(path: "peer"), operation: entry,
            metadata: f.metadata, owner: owner, bytes: f.bytes, now: now.addingTimeInterval(62))
        let holder = try AttachmentLifecycleChild(a); defer { holder.stop() }
        let peer = try AttachmentLifecycleChild(b); defer { peer.stop() }
        #expect(holder.process.processIdentifier != peer.process.processIdentifier)
        try await attachmentProcessWait(a.directory, "ready"); try await attachmentProcessWait(b.directory, "ready")
        try holder.signal("start"); try await attachmentProcessWait(a.directory, "held-sql")
        try peer.signal("start"); try await attachmentProcessWait(b.directory, "blob-written")
        try await expectLifecycleChildWaits(peer)
        #expect(try await references.uploads().isEmpty)
        #expect(try await references.referenceCount(blobID: f.metadata.id) == 0)
        #expect(try await references.blob(id: f.metadata.id)?.state == .quarantined)
        try holder.signal("release")
        #expect(try await holder.finish()?.deleted == 1)
        let admitted = try #require(try await peer.finish())
        #expect(admitted.metadata.id == f.metadata.id)
        #expect(try await references.uploads().isEmpty)
        #expect(try await references.referenceCount(blobID: f.metadata.id) == 1)
        #expect(try await references.blob(id: f.metadata.id)?.state == .active)
        #expect(try await lifecycle.data(for: admitted.metadata, owner: owner) == f.bytes)
        #expect(!FileManager.default.fileExists(atPath: f.quarantine.path))
        #expect(try await references.usage() == .init(activeBytes: f.metadata.byteCount, quarantinedBytes: 0, stagedBytes: 0, uniqueBlobCount: 1))
        try JSONEncoder().encode(try await references.usage()).write(to: output.appending(path: "final-usage.json"), options: .atomic)
    }

    private func expectLifecycleChildWaits(_ child: AttachmentLifecycleChild) async throws {
        let deadline = ContinuousClock.now + .milliseconds(100)
        while !child.hasExited, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!child.hasExited)
        #expect(!FileManager.default.fileExists(atPath: child.request.directory.appending(path: "response.json").path))
    }

    private func processEvidenceDirectory(_ sandbox: URL, name: String) throws -> URL {
        let base = ProcessInfo.processInfo.environment["FILICON_LIFECYCLE_PROCESS_OUTPUT"].map { URL(fileURLWithPath: $0) }
            ?? sandbox.appending(path: "process-evidence")
        let output = base.appending(path: name)
        try #require(!FileManager.default.fileExists(atPath: output.path))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }

    @Test(arguments: ["quarantine", "restore"])
    func oppositeTransfersWaitForTheSameRoot(firstOperation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let second = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let moving = Task {
            if firstOperation == "quarantine" { try await first.quarantine(id: f.metadata.id) }
            else { try await first.restore(id: f.metadata.id) }
        }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let reversing = Task {
            defer { peer.finish() }
            if firstOperation == "quarantine" { try await second.restore(id: f.metadata.id) }
            else { try await second.quarantine(id: f.metadata.id) }
        }
        try await expectFileOperationWaits(peer)
        held.release()
        try await moving.value; try await reversing.value
        let expected = firstOperation == "quarantine" ? f.active : f.quarantine
        let other = firstOperation == "quarantine" ? f.quarantine : f.active
        #expect((try? Data(contentsOf: expected)) == f.bytes)
        #expect(!FileManager.default.fileExists(atPath: other.path))
        let inventory = try await second.inventory()
        #expect(inventory.active.count + inventory.quarantined.count == 1)
        if (try? Data(contentsOf: expected)) == f.bytes {
            try await second.restore(id: f.metadata.id)
            #expect(try await second.data(for: f.metadata) == f.bytes)
        }
    }

    @Test(arguments: ["garbage", "delete-quarantine", "remove-active", "temporary", "inventory"])
    func deletionWaitsForATransferRootLock(operation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let second = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let now = Date(timeIntervalSince1970: 10_000)
        let references = try AttachmentReferenceRepository(databaseURL: f.sandbox.appending(path: "index.sqlite"))
        #expect(try await references.recordUnindexedBlob(id: f.metadata.id, byteCount: f.metadata.byteCount, at: now))
        let collector = AttachmentLifecycle(store: second, references: references,
            configuration: .init(quarantineGracePeriod: 60), clock: { now.addingTimeInterval(61) })
        let temporary = f.root.appending(path: ".ingest-cleanup")
        try f.bytes.write(to: temporary)
        let moving = Task { try await first.restore(id: f.metadata.id) }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let deleting = Task<AttachmentGarbageCollectionReport?, Error> {
            defer { peer.finish() }
            if operation == "garbage" { return try await collector.collectGarbage() }
            if operation == "delete-quarantine" { try await second.deleteQuarantined(id: f.metadata.id) }
            else if operation == "temporary" { try await second.removeTemporaryFile(temporary) }
            else if operation == "inventory" { _ = try await second.inventory() }
            else { try await second.remove(id: f.metadata.id) }
            return nil
        }
        try await expectFileOperationWaits(peer)
        held.release()
        try await moving.value
        let report = try await deleting.value
        if operation == "garbage" {
            #expect(report?.deleted == 1)
            #expect(try await references.blob(id: f.metadata.id) == nil)
        }
        #expect(!FileManager.default.fileExists(atPath: f.quarantine.path))
        if operation == "remove-active" { #expect(!FileManager.default.fileExists(atPath: f.active.path)) }
        else { #expect((try? Data(contentsOf: f.active)) == f.bytes) }
        #expect(FileManager.default.fileExists(atPath: temporary.path) == (operation != "temporary"))
    }

    @Test(arguments: ["stage", "commit", "reference"])
    func ownershipAdmissionWaitsForAFileTransfer(entry: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let now = Date(timeIntervalSince1970: 10_000), owner = AttachmentReferenceOwner(conversationID: UUID(), messageID: UUID())
        let database = f.sandbox.appending(path: "index.sqlite")
        let references = try AttachmentReferenceRepository(databaseURL: database)
        let observer = try AttachmentReferenceRepository(databaseURL: database)
        let initial = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root), references: references, clock: { now })
        let original: StagedAttachment?
        if entry == "commit" {
            original = try await initial.stage(data: f.bytes, filename: f.metadata.filename, declaredMIMEType: f.metadata.mimeType)
        } else { original = nil }
        let held = AttachmentFileProbe(holdDuplicate: true), peer = AttachmentFileProbe()
        defer { held.release() }
        let first = AttachmentStore(rootURL: f.root, faultInjector: { held.inject($0) })
        let incoming = AttachmentLifecycle(store: AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) }),
            references: references, clock: { now })
        let moving = Task { try await first.quarantine(id: f.metadata.id) }
        try await waitForFileProbe { held.hasValidatedDuplicate }
        let admitting = Task<StagedAttachment?, Error> {
            defer { peer.finish() }
            if entry == "stage" {
                return try await incoming.stage(data: f.bytes, filename: f.metadata.filename, declaredMIMEType: f.metadata.mimeType)
            }
            if let original { _ = try await incoming.commit(original, to: owner) }
            else { try await incoming.addReference(f.metadata, owner: owner) }
            return nil
        }
        try await expectFileOperationWaits(peer)
        #expect(try await observer.referenceCount(blobID: f.metadata.id) == 0)
        #expect(try await observer.blob(id: f.metadata.id) == nil)
        #expect(try await observer.uploads().map(\.token) == original.map { [$0.id] } ?? [])
        held.release()
        try await moving.value
        if let staged = try await admitting.value { _ = try await incoming.commit(staged, to: owner) }
        #expect((try? await incoming.data(for: f.metadata, owner: owner)) == f.bytes)
        #expect(try await observer.referenceCount(blobID: f.metadata.id) == 1)
        #expect(try await observer.uploads().isEmpty)
    }

    @Test(arguments: ["quarantine", "restore", "ingest-data", "ingest-file", "ingest-prepared"])
    func transferWaitsForAnIndependentProcessRootLock(operation: String) async throws {
        let f = try coordinationFixture(); defer { try? FileManager.default.removeItem(at: f.sandbox) }
        let source = f.sandbox.appending(path: "source.txt"); try f.bytes.write(to: source)
        let ready = f.sandbox.appending(path: "lock-ready"), release = f.sandbox.appending(path: "release-lock")
        let process = Process()
        let terminated = AttachmentFileProbe()
        process.terminationHandler = { _ in terminated.finish() }
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", """
        import fcntl, os, sys, time
        root, ready, release = sys.argv[1:]
        fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        fcntl.flock(fd, fcntl.LOCK_EX)
        open(ready, 'x').close()
        deadline = time.monotonic() + 10
        while not os.path.exists(release):
            if time.monotonic() > deadline: sys.exit(2)
            time.sleep(0.01)
        os.close(fd)
        """, f.root.path, ready.path, release.path]
        process.standardOutput = Pipe(); process.standardError = Pipe()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await waitForFileProbe { FileManager.default.fileExists(atPath: ready.path) }
        let peer = AttachmentFileProbe()
        let store = AttachmentStore(rootURL: f.root, faultInjector: { peer.inject($0) })
        let moving = Task {
            defer { peer.finish() }
            if operation == "quarantine" { try await store.quarantine(id: f.metadata.id) }
            else if operation == "restore" { try await store.restore(id: f.metadata.id) }
            else if operation == "ingest-file" { _ = try await store.ingest(fileURL: source, declaredMIMEType: "text/plain") }
            else if operation == "ingest-data" { _ = try await store.ingest(data: f.bytes, filename: "data.txt", declaredMIMEType: "text/plain") }
            else { _ = try await store.ingest(prepared: PreparedAgentPublicationFile(bytes: f.bytes, filename: "prepared.txt"), createdAt: .now) }
        }
        try await expectFileOperationWaits(peer)
        #expect((try? Data(contentsOf: f.active)) == f.bytes)
        #expect((try? Data(contentsOf: f.quarantine)) == f.bytes)
        try Data().write(to: release)
        try await waitForFileProbe { terminated.hasFinished }
        #expect(process.terminationStatus == 0)
        try await moving.value
        let destination = operation == "quarantine" ? f.quarantine : f.active
        #expect((try? Data(contentsOf: destination)) == f.bytes)
        let inventory = try await store.inventory()
        #expect(inventory.active.count + inventory.quarantined.count == (operation.hasPrefix("ingest-") ? 2 : 1))
    }

    private func waitForFileProbe(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    private func expectFileOperationWaits(_ probe: AttachmentFileProbe) async throws {
        try await waitForFileProbe { probe.hasAttempted || probe.hasFinished }
        #expect(probe.hasAttempted)
        let deadline = ContinuousClock.now + .milliseconds(100)
        while !probe.hasFinished, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!probe.hasFinished)
        #expect(!probe.hasValidatedDuplicate)
    }

    private func coordinationFixture() throws -> (sandbox: URL, root: URL, metadata: AttachmentMetadata, bytes: Data, active: URL, quarantine: URL) {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let root = sandbox.appending(path: "blobs"), bytes = Data("One CAS root must coordinate every destructive operation".utf8)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let metadata = AttachmentMetadata(id: id, filename: "parallel.txt", mimeType: "text/plain", byteCount: Int64(bytes.count), kind: .document)
        let active = root.appending(path: String(id.prefix(2))).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(id.prefix(2))).appending(path: id)
        for url in [active, quarantine] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
        }
        return (sandbox, root, metadata, bytes, active, quarantine)
    }

    @Test(arguments: ["quarantine", "restore"],
        ["duplicate", "destination-corrupt", "destination-truncated", "destination-tail", "source-corrupt",
         "source-only-corrupt", "move", "already-moved", "missing", "empty", "chunked", "oversized"])
    func transfersPreserveVerifiedCopies(operation: String, scenario: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let manager = FileManager.default, root = sandbox.appending(path: "blobs")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = scenario == "empty" ? Data() : Data(repeating: 42,
            count: scenario == "chunked" || scenario == "destination-tail" ? 256 * 1_024 + 1 : 61)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let metadata = AttachmentMetadata(id: id, filename: "copy.dat", mimeType: "application/octet-stream", byteCount: Int64(bytes.count), kind: .other)
        let active = root.appending(path: String(id.prefix(2))).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: String(id.prefix(2))).appending(path: id)
        let source = operation == "quarantine" ? active : quarantine
        let destination = operation == "quarantine" ? quarantine : active
        let hasSource = scenario != "already-moved" && scenario != "missing"
        let hasDestination = scenario == "duplicate" || scenario.hasPrefix("destination-") || scenario == "source-corrupt" || scenario == "already-moved"
        var sourceBytes = bytes, destinationBytes = bytes
        if scenario == "source-corrupt" || scenario == "source-only-corrupt" { sourceBytes[0] ^= 0xff }
        if scenario == "destination-corrupt" { destinationBytes[0] ^= 0xff }
        if scenario == "destination-truncated" { destinationBytes.removeLast() }
        if scenario == "destination-tail" { destinationBytes[destinationBytes.count - 1] ^= 0xff }
        if hasSource {
            try manager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sourceBytes.write(to: source)
            if scenario == "oversized" {
                let handle = try FileHandle(forWritingTo: source)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(AttachmentLimits.videoBytes + 1))
            }
        }
        if hasDestination {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try destinationBytes.write(to: destination)
        }
        let store = AttachmentStore(rootURL: root)
        let rejects = scenario.hasPrefix("destination-") || scenario == "source-only-corrupt" || scenario == "oversized" || scenario == "missing"
        do {
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
            if rejects { Issue.record("Transfer discarded unverified CAS content: \(operation), \(scenario)") }
        } catch {
            #expect(rejects)
            #expect(error as? AttachmentStoreError == (scenario == "missing" ? .missing(id) : .corrupt(id)))
        }
        if rejects {
            #expect(manager.fileExists(atPath: source.path) == hasSource)
            #expect(manager.fileExists(atPath: destination.path) == hasDestination)
            if hasSource {
                if scenario == "oversized" {
                    #expect((try? manager.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.int64Value == AttachmentLimits.videoBytes + 1)
                } else { #expect((try? Data(contentsOf: source)) == sourceBytes) }
            }
            if hasDestination { #expect((try? Data(contentsOf: destination)) == destinationBytes) }
        } else {
            #expect(!manager.fileExists(atPath: source.path))
            #expect(try Data(contentsOf: destination) == bytes)
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
            let reopened = AttachmentStore(rootURL: root)
            try await reopened.restore(id: id)
            #expect(try await reopened.data(for: metadata) == bytes)
        }
    }

    @Test(arguments: ["quarantine", "restore"],
        ["source-link", "destination-link", "source-shard-link", "destination-shard-link", "root-link", "quarantine-link",
         "source-fifo", "destination-fifo", "source-directory", "destination-directory"])
    func transfersRejectUnsafePathsWithoutChangingCopies(operation: String, replacement: String) async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let manager = FileManager.default, root = sandbox.appending(path: "blobs"), outside = sandbox.appending(path: "outside")
        let bytes = Data("The transfer must stay inside its pinned CAS directories".utf8)
        let id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), prefix = String(id.prefix(2))
        let active = root.appending(path: prefix).appending(path: id)
        let quarantine = root.appending(path: "quarantine").appending(path: prefix).appending(path: id)
        let source = operation == "quarantine" ? active : quarantine
        let destination = operation == "quarantine" ? quarantine : active
        for path in [source, destination] {
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: path)
        }
        let protected = [outside.appending(path: "payload"), outside.appending(path: id),
            outside.appending(path: prefix).appending(path: id), outside.appending(path: "quarantine").appending(path: prefix).appending(path: id)]
        for path in protected {
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: path)
        }
        if replacement.hasPrefix("source-") { try manager.removeItem(at: destination) }
        let leaf = replacement.hasPrefix("source-") ? source : destination
        if replacement == "root-link" || replacement == "quarantine-link" {
            let path = replacement == "root-link" ? root : root.appending(path: "quarantine")
            try manager.removeItem(at: path)
            try manager.createSymbolicLink(at: path, withDestinationURL: outside)
        } else if replacement.hasSuffix("shard-link") {
            try manager.removeItem(at: leaf.deletingLastPathComponent())
            try manager.createSymbolicLink(at: leaf.deletingLastPathComponent(), withDestinationURL: outside)
        } else {
            try manager.removeItem(at: leaf)
            if replacement.hasSuffix("link") { try manager.createSymbolicLink(at: leaf, withDestinationURL: protected[0]) }
            else if replacement.hasSuffix("fifo") { try #require(mkfifo(leaf.path, 0o600) == 0) }
            else { try manager.createDirectory(at: leaf, withIntermediateDirectories: false) }
        }
        let sourceIdentity = transferFileIdentity(source), destinationIdentity = transferFileIdentity(destination)
        let outsideNames = try manager.subpathsOfDirectory(atPath: outside.path).sorted()
        let store = AttachmentStore(rootURL: root)
        await #expect(throws: AttachmentStoreError.corrupt(id)) {
            if operation == "quarantine" { try await store.quarantine(id: id) }
            else { try await store.restore(id: id) }
        }
        #expect(transferFileIdentity(source) == sourceIdentity)
        #expect(transferFileIdentity(destination) == destinationIdentity)
        #expect(try manager.subpathsOfDirectory(atPath: outside.path).sorted() == outsideNames)
        for path in protected { #expect((try? Data(contentsOf: path)) == bytes) }
    }

    private func transferFileIdentity(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return "\(info.st_mode):\(info.st_ino):\(info.st_size)"
    }

    @Test func contentAddressedRoundTripAndDeduplication() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "notes.txt")
        let bytes = Data("native Swift attachment".utf8)
        try bytes.write(to: source)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs", directoryHint: .isDirectory))

        let first = try await store.ingest(fileURL: source)
        let second = try await store.ingest(fileURL: source)

        #expect(first.id == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        #expect(first.id == second.id)
        #expect(first.mimeType == "text/plain")
        #expect(first.kind == .document)
        #expect(try await store.data(for: first) == bytes)
    }

    @Test func rejectsOversizedRegularAttachmentBeforeCopying() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "large.txt")
        let handle = FileHandle(forWritingAtPath: source.path) ?? {
            FileManager.default.createFile(atPath: source.path, contents: nil)
            return FileHandle(forWritingAtPath: source.path)!
        }()
        try handle.truncate(atOffset: UInt64(AttachmentLimits.regularBytes + 1))
        try handle.close()
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.ingest(fileURL: source)
        }
    }

    @Test func rejectsSymlinkAndCorruptIdentifier() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let source = sandbox.appending(path: "source.txt")
        let link = sandbox.appending(path: "link.txt")
        try Data("x".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.ingest(fileURL: link)
        }
        let invalid = AttachmentMetadata(id: "../escape", filename: "x", mimeType: "text/plain", byteCount: 1, kind: .document)
        await #expect(throws: AttachmentStoreError.self) {
            _ = try await store.data(for: invalid)
        }
    }

    @Test func ingestsReceivedDataWithTrimmedMetadataAndContentAddressedDeduplication() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let bytes = Data("downloaded channel attachment".utf8)
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs", directoryHint: .isDirectory))

        let first = try await store.ingest(
            data: bytes,
            filename: "  photo.PNG  ",
            declaredMIMEType: "  image/png  "
        )
        let second = try await store.ingest(
            data: bytes,
            filename: "photo.PNG",
            declaredMIMEType: "image/png"
        )

        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #expect(first.id == digest)
        #expect(second.id == first.id)
        #expect(second.filename == first.filename)
        #expect(second.mimeType == first.mimeType)
        #expect(second.byteCount == first.byteCount)
        #expect(second.kind == first.kind)
        #expect(first.filename == "photo.PNG")
        #expect(first.mimeType == "image/png")
        #expect(first.byteCount == Int64(bytes.count))
        #expect(first.kind == .image)
        #expect(try await store.data(for: first) == bytes)

        let entries = try FileManager.default.contentsOfDirectory(atPath: sandbox.appending(path: "blobs").path)
        #expect(entries == [String(digest.prefix(2))])
        let blobs = try FileManager.default.contentsOfDirectory(
            atPath: sandbox.appending(path: "blobs").appending(path: String(digest.prefix(2))).path
        )
        #expect(blobs == [digest])
    }

    @Test func receivedDataRejectsUnsafeNamesMissingMIMEAndOversizePayloads() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let store = AttachmentStore(rootURL: sandbox.appending(path: "blobs"))

        for filename in ["", "../escape.txt", "/absolute.txt", "folder/child.txt", "C:\\absolute.txt", "line\u{0000}break.txt"] {
            await #expect(throws: AttachmentStoreError.invalidFilename) {
                _ = try await store.ingest(data: Data("x".utf8), filename: filename, declaredMIMEType: "text/plain")
            }
        }

        await #expect(throws: AttachmentStoreError.corrupt("missing-mime-type")) {
            _ = try await store.ingest(data: Data("x".utf8), filename: "note.txt", declaredMIMEType: "  \n")
        }

        let oversized = Data(repeating: 0, count: Int(AttachmentLimits.regularBytes + 1))
        await #expect(throws: AttachmentStoreError.tooLarge(
            filename: "large.txt", limitBytes: AttachmentLimits.regularBytes
        )) {
            _ = try await store.ingest(data: oversized, filename: "large.txt", declaredMIMEType: "text/plain")
        }
        #expect(!FileManager.default.fileExists(atPath: sandbox.appending(path: "blobs").path))
    }
}
