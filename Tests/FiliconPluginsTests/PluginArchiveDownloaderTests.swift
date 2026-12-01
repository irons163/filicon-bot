import Foundation
import XCTest
@testable import FiliconPlugins

private final class PluginDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if request.value(forHTTPHeaderField: "Authorization") != nil || request.value(forHTTPHeaderField: "Cookie") != nil {
            client?.urlProtocol(self, didFailWithError: URLError(.userAuthenticationRequired)); return
        }
        let name = url.lastPathComponent
        let status = name == "status.zip" ? 403 : 200
        let headers = name == "declared.zip" ? ["Content-Length": "1000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if name == "stall.zip" { return }
        if name == "stream.zip" {
            client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 12))
            client?.urlProtocol(self, didLoad: Data(repeating: 2, count: 12))
        } else { client?.urlProtocol(self, didLoad: Data("archive".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class PluginArchiveDownloaderTests: XCTestCase {
    private func fixture() throws -> (URL, PluginArchiveDownloader) {
        let root = FileManager.default.temporaryDirectory.appending(path: "FiliconDownloadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PluginDownloadProtocol.self]
        return (root, PluginArchiveDownloader(configuration: config, maximumBytes: 16, stagingRoot: root))
    }

    func testDownloadUsesPrivateTemporaryDirectoryAndPreservesOtherFiles() async throws {
        let (root, downloader) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let sentinel = root.appending(path: "archive.zip")
        try Data("keep".utf8).write(to: sentinel)
        let downloaded = try await downloader.withArchive(from: URL(string: "https://example.test/ok.zip")!) { archive in
            (try Data(contentsOf: archive), archive)
        }
        XCTAssertEqual(downloaded.0, Data("archive".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloaded.1.path))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["archive.zip"])
    }

    func testOversizedOrInvalidResponsesNeverReachInstaller() async throws {
        let (root, downloader) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        for name in ["declared.zip", "stream.zip", "status.zip"] {
            do {
                _ = try await downloader.withArchive(from: URL(string: "https://example.test/\(name)")!) { _ in true }
                XCTFail("Invalid response must fail: \(name)")
            } catch let error as PluginError {
                XCTAssertEqual(error, name == "status.zip" ? .malformedCatalog : .archiveTooLarge)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        }
        for value in ["http://example.test/a.zip", "https://user:password@example.test/a.zip"] {
            do { _ = try await downloader.withArchive(from: URL(string: value)!) { _ in true }; XCTFail("Unsafe URL must fail") }
            catch let error as PluginError { XCTAssertEqual(error, .malformedCatalog) }
        }
    }

    func testCancellationRemovesPartialDownload() async throws {
        let (root, downloader) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let task = Task { try await downloader.withArchive(from: URL(string: "https://example.test/stall.zip")!) { _ in true } }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled download must stop") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testCancellationAfterOperationBeginsPreservesItsCompletedResult() async throws {
        let (root, downloader) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let gate = DownloadOperationGate()
        let task = Task {
            try await downloader.withArchive(from: URL(string: "https://example.test/ok.zip")!) { _ in
                await gate.pause()
                return "completed"
            }
        }
        for _ in 0..<500 where !(await gate.entered) { try await Task.sleep(for: .milliseconds(10)) }
        guard await gate.entered else { await gate.release(); task.cancel(); return XCTFail("Operation did not start") }
        task.cancel()
        await gate.release()
        let value = try await task.value
        XCTAssertEqual(value, "completed")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
}

private actor DownloadOperationGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
