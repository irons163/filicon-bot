import Foundation
import CryptoKit
import Testing
import CustomDump
import FiliconDomain
@testable import FiliconChannels

private final class ChannelOAuthTestHandoffFence: SynchronousExecutionFence, @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    private let gate = DispatchSemaphore(value: 0)
    let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    func invalidate() { lock.lock(); valid = false; lock.unlock() }
    func release() { gate.signal() }
    func check() throws {
        lock.lock(); let allowed = valid; lock.unlock()
        guard allowed else { throw CancellationError() }
    }
    func commit<Value>(_ operation: () throws -> Value) throws -> Value {
        entered.continuation.yield(())
        guard gate.wait(timeout: .now() + 5) == .success else { throw CancellationError() }
        lock.lock(); defer { lock.unlock() }
        try Task.checkCancellation()
        guard valid else { throw CancellationError() }
        return try operation()
    }
    func combining(_ other: any SynchronousExecutionFence) throws -> any SynchronousExecutionFence { throw CancellationError() }
}

private enum ConnectorFailure: Error { case transient }

private final class MockChannelURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private final class ChannelStreamingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    private var stopped = false
    private var ingested = 0
    var chunksSent: Int { lock.withLock { sent } }
    var wasStopped: Bool { lock.withLock { stopped } }
    var ingestCount: Int { lock.withLock { ingested } }
    func recordChunk() { lock.withLock { sent += 1 } }
    func stop() { lock.withLock { stopped = true } }
    func recordIngest() { lock.withLock { ingested += 1 } }
}

private final class StreamingChannelURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var probe: ChannelStreamingProbe?
    nonisolated(unsafe) static var advertisedSize = 1_024
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let file = ["files.slack.com", "cdn.discordapp.com"].contains(url.host ?? "")
        let json: Any
        switch url.path {
        case "/api/auth.test": json = ["ok": true, "user_id": "SELF"]
        case "/api/conversations.history": json = ["ok": true, "messages": [["ts": "1.000000", "user": "U", "text": "one",
            "files": [["name": "file.txt", "size": Self.advertisedSize, "url_private_download": "https://files.slack.com/fixture"]]]]]
        case "/api/v10/users/@me": json = ["id": "SELF", "username": "Fixture"]
        default: json = [["id": "1001", "content": "one", "timestamp": "2026-08-28T00:00:00Z",
            "author": ["id": "U", "username": "Fixture"],
            "attachments": [["filename": "file.txt", "size": Self.advertisedSize, "url": "https://cdn.discordapp.com/fixture"]]]]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": file ? "text/plain" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !file {
            if let data = try? JSONSerialization.data(withJSONObject: json) { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let probe = Self.probe
        DispatchQueue.global().async { [self] in
            let chunk = Data(repeating: 65, count: 64 * 1_024)
            for _ in 0..<64 {
                guard !lock.withLock({ cancelled }) else { return }
                client?.urlProtocol(self, didLoad: chunk)
                probe?.recordChunk()
                Thread.sleep(forTimeInterval: 0.01)
            }
            if !lock.withLock({ cancelled }) { client?.urlProtocolDidFinishLoading(self) }
        }
    }
    override func stopLoading() {
        lock.withLock { cancelled = true }
        if ["files.slack.com", "cdn.discordapp.com"].contains(request.url?.host ?? "") { Self.probe?.stop() }
    }
}

private final class OversizedHeaderChannelURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var probe: ChannelStreamingProbe?
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "application/json", "Content-Length": String(16 * 1_024 * 1_024 + 1)
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let probe = Self.probe
        DispatchQueue.global().async { [self] in
            let chunk = Data(repeating: 65, count: 64 * 1_024)
            for _ in 0..<64 {
                Thread.sleep(forTimeInterval: 0.01)
                guard !lock.withLock({ cancelled }) else { return }
                client?.urlProtocol(self, didLoad: chunk)
                probe?.recordChunk()
            }
            if !lock.withLock({ cancelled }) { client?.urlProtocolDidFinishLoading(self) }
        }
    }
    override func stopLoading() { lock.withLock { cancelled = true }; Self.probe?.stop() }
}

private final class RedirectChannelURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var capture: RequestCapture?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.capture?.append(request)
        guard let source = request.url else { return }
        let destination = URL(string: "https://untrusted.example/receive")!
        let response = HTTPURLResponse(url: source, statusCode: 302, httpVersion: "HTTP/1.1",
                                       headerFields: ["Location": destination.absoluteString])!
        client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: destination), redirectResponse: response)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct CapturedRequest: @unchecked Sendable {
    let url: URL?
    let method: String?
    let headers: [String: String]
    let body: Data?
    init(_ request: URLRequest) {
        url = request.url; method = request.httpMethod; headers = request.allHTTPHeaderFields ?? [:]
        if let httpBody = request.httpBody { body = httpBody }
        else if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            body = data
        } else { body = nil }
    }
    func header(_ field: String) -> String? { headers.first { $0.key.caseInsensitiveCompare(field) == .orderedSame }?.value }
}

private final class RequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CapturedRequest] = []
    func append(_ request: URLRequest) { lock.withLock { storage.append(CapturedRequest(request)) } }
    var requests: [CapturedRequest] { lock.withLock { storage } }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date
    init(_ value: Date) { storage = value }
    var value: Date { lock.withLock { storage } }
    func set(_ value: Date) { lock.withLock { storage = value } }
}

private func mockedChannelSession(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) -> URLSession {
    MockChannelURLProtocol.handler = handler
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MockChannelURLProtocol.self]
    return URLSession(configuration: configuration)
}

private func channelResponse(_ request: URLRequest, status: Int = 200, json: Any) throws -> (HTTPURLResponse, Data) {
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    return (response, try JSONSerialization.data(withJSONObject: json))
}

private func channelDataResponse(_ request: URLRequest, status: Int = 200, headers: [String: String] = [:], data: Data) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!, data)
}

private func casAttachment(_ data: Data, filename: String, mimeType: String) -> ChannelAttachment {
    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return .init(blobID: digest, filename: filename, mimeType: mimeType, byteCount: Int64(data.count))
}

private actor ConnectorProbe {
    var attempts = 0
    var keys: [UUID] = []
    var failUntil = 0
    var authExpired = false
    func configure(failUntil: Int = 0, authExpired: Bool = false) {
        self.failUntil = failUntil
        self.authExpired = authExpired
    }
    func send(key: UUID) throws {
        attempts += 1
        keys.append(key)
        if authExpired { throw ChannelServiceError.authExpired("sign in again") }
        if attempts <= failUntil { throw ConnectorFailure.transient }
    }
}

private actor EventBatchProbeForChannelCursor {
    private(set) var events: [ChannelEnvelope] = []
    @discardableResult func record(_ event: ChannelEnvelope) -> Int { events.append(event); return events.count }
}

private enum BacklogFixtureComplete: Error { case complete }

private actor ChannelBackpressureGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}

private actor DemandLifecycleProbe {
    private(set) var produced = 0
    private(set) var stopped = false
    func record() { produced += 1 }
    func finish() { stopped = true }
}

private final class CursorPostWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func afterWrite() throws {
        let fail = lock.withLock { let value = armed; armed = false; return value }
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
}

private final class BacklogTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { value } }
    func advance(_ duration: Duration) { lock.withLock { value = value.advanced(by: duration) } }
}

private struct ProbeConnector: ChannelConnector {
    let descriptor = ChannelConnectorDescriptor(id: "probe", displayName: "Probe")
    let probe: ConnectorProbe
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        try await probe.send(key: idempotencyKey)
    }
}

@Suite("External channels", .serialized)
struct ChannelTests {
    @Test(arguments: ["cancel", "account"])
    func oauthTokenExchangeCannotStartAfterRevocation(mode: String) async throws {
        let captured = RequestCapture()
        let session = mockedChannelSession { request in
            captured.append(request)
            return try channelResponse(request, json: ["access_token": "fixture", "token_type": "Bearer"])
        }
        defer { session.invalidateAndCancel() }
        let coordinator = ChannelOAuthCoordinator(session: session), fence = ChannelOAuthTestHandoffFence()
        defer { fence.release(); fence.entered.continuation.finish() }
        let redirect = URL(string: "http://127.0.0.1:45678/oauth/callback")!
        let request = try await coordinator.begin(configuration: .slack(clientID: "fixture"), redirectURI: redirect)
        let callback = URL(string: "\(redirect.absoluteString)?code=fixture&state=\(request.state)")!
        let task = Task { try await coordinator.complete(callbackURL: callback, executionFence: fence) }
        var events = fence.entered.stream.makeAsyncIterator()
        _ = await events.next()
        if mode == "cancel" { task.cancel() } else { fence.invalidate() }
        fence.release()
        do { _ = try await task.value; Issue.record("Revoked OAuth must not exchange a code") } catch { }
        #expect(captured.requests.isEmpty, "The token request must not reach the URLSession loader")
    }
    @Test(arguments: ["slack", "discord"])
    func oversizedAPIResponseIsRejected(platform: String) async throws {
        let payload = String(repeating: "x", count: 16 * 1_024 * 1_024 + 1)
        let session = mockedChannelSession { request in
            if platform == "slack" {
                return try channelResponse(request, json: ["ok": true, "user_id": "SELF", "padding": payload])
            }
            return try channelResponse(request, json: ["id": "SELF", "username": "Fixture", "padding": payload])
        }
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture")
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, resolveSecret: { _ in "fixture" })
            : DiscordChannelConnector(session: session, resolveSecret: { _ in "fixture" })
        do {
            _ = try await connector.profile(connection: connection)
            Issue.record("Expected the oversized response to be rejected")
        } catch RESTChannelConnectorError.responseTooLarge(let limit) { #expect(limit == 16 * 1_024 * 1_024) }
    }

    @Test(arguments: ["slack", "discord"])
    func oversizedDeclaredAPIResponseIsCancelled(platform: String) async throws {
        let probe = ChannelStreamingProbe(); OversizedHeaderChannelURLProtocol.probe = probe
        defer { OversizedHeaderChannelURLProtocol.probe = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedHeaderChannelURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture")
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, resolveSecret: { _ in "fixture" })
            : DiscordChannelConnector(session: session, resolveSecret: { _ in "fixture" })
        do {
            _ = try await connector.profile(connection: connection)
            Issue.record("Expected the oversized response to be rejected")
        } catch RESTChannelConnectorError.responseTooLarge(let limit) { #expect(limit == 16 * 1_024 * 1_024) }
        let deadline = ContinuousClock.now + .seconds(3)
        while !probe.wasStopped, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.wasStopped)
        #expect(probe.chunksSent < 64)
    }

    @Test(arguments: ["slack", "discord"])
    func oversizedAttachmentIsStoppedBeforeCursorOrBlobCommit(platform: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-stream-limit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ChannelStreamingProbe(); StreamingChannelURLProtocol.probe = probe; StreamingChannelURLProtocol.advertisedSize = 1_024
        defer { StreamingChannelURLProtocol.probe = nil; StreamingChannelURLProtocol.advertisedSize = 1_024 }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StreamingChannelURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let ingest: ChannelBlobIngestor = { data, filename, mime in
            probe.recordIngest()
            return casAttachment(data, filename: filename, mimeType: mime)
        }
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
            : DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let initialCursor = platform == "slack" ? "0.000000" : "1000"
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: initialCursor)
        try await service.saveConnection(connection); await service.register(connector)
        let received = EventBatchProbeForChannelCursor()
        try await service.start(connectionID: connection.id) { event in await received.record(event) }
        let deadline = ContinuousClock.now + .seconds(5)
        // Publishing the failure and URLProtocol.stopLoading happen on
        // different queues. Wait for both observable outcomes.
        while ContinuousClock.now < deadline {
            if probe.wasStopped, !(await service.failureWakes()).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!(await service.failureWakes().isEmpty))
        #expect(probe.wasStopped)
        #expect(probe.chunksSent > 0 && probe.chunksSent < 64)
        #expect(probe.ingestCount == 0)
        #expect(await received.events.isEmpty)
        #expect(await service.inboundEvents().isEmpty)
        #expect(await service.connections().first?.cursor == initialCursor)
        #expect(await service.connections().first?.channelCursors == nil)
        await service.stop(connectionID: connection.id)
    }

    @Test(arguments: ["slack", "discord"])
    func stoppingListenerCancelsAttachmentDownload(platform: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-download-stop-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let probe = ChannelStreamingProbe(); StreamingChannelURLProtocol.probe = probe
        StreamingChannelURLProtocol.advertisedSize = 4 * 1_024 * 1_024
        defer { StreamingChannelURLProtocol.probe = nil; StreamingChannelURLProtocol.advertisedSize = 1_024 }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [StreamingChannelURLProtocol.self]
        let session = URLSession(configuration: configuration); defer { session.invalidateAndCancel() }
        let ingest: ChannelBlobIngestor = { data, filename, mime in probe.recordIngest(); return casAttachment(data, filename: filename, mimeType: mime) }
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
            : DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let initialCursor = platform == "slack" ? "0.000000" : "1000"
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: initialCursor)
        try await service.saveConnection(connection); await service.register(connector)
        try await service.start(connectionID: connection.id) { _ in Issue.record("Cancelled download reached the host") }
        let deadline = ContinuousClock.now + .seconds(5)
        while probe.chunksSent < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.chunksSent >= 2)
        await service.stop(connectionID: connection.id)
        while !probe.wasStopped, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(probe.wasStopped && probe.chunksSent < 64)
        #expect(probe.ingestCount == 0)
        #expect(await service.inboundEvents().isEmpty)
        #expect(await service.connections().first?.cursor == initialCursor)
    }

    @Test(arguments: ["slack", "discord"])
    func transientAttachmentErrorCanExceedTheDeclaredFileSize(platform: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-attachment-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            switch request.url?.path {
            case "/api/auth.test": return try channelResponse(request, json: ["ok": true, "user_id": "SELF"])
            case "/api/conversations.history": return try channelResponse(request, json: ["ok": true, "messages": [[
                "ts": "1.000000", "user": "U", "text": "one",
                "files": [["name": "file.txt", "size": 1, "url_private_download": "https://files.slack.com/fixture"]]]]])
            case "/api/v10/users/@me": return try channelResponse(request, json: ["id": "SELF", "username": "Fixture"])
            case "/api/v10/channels/C1/messages": return try channelResponse(request, json: [[
                "id": "1001", "content": "one", "timestamp": "2026-08-28T00:00:00Z", "author": ["id": "U"],
                "attachments": [["filename": "file.txt", "size": 1, "url": "https://cdn.discordapp.com/fixture"]]]])
            default:
                let attempts = capture.requests.filter { $0.url?.path == "/fixture" }.count
                if attempts == 1 { return try channelResponse(request, status: 503, json: ["error": "temporary"] ) }
                return channelDataResponse(request, headers: ["Content-Type": "text/plain"], data: Data("A".utf8))
            }
        }
        let ingest: ChannelBlobIngestor = { data, filename, mime in casAttachment(data, filename: filename, mimeType: mime) }
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
            : DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"),
            inboundRetryDelay: { _ in try await Task.sleep(for: .milliseconds(10)) })
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: platform == "slack" ? "0.000000" : "1000")
        try await service.saveConnection(connection); await service.register(connector)
        let received = EventBatchProbeForChannelCursor()
        try await service.start(connectionID: connection.id) { event in await received.record(event) }
        let deadline = ContinuousClock.now + .seconds(5)
        while await received.events.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await received.events.count == 1)
        #expect(await received.events.first?.attachments.first?.byteCount == 1)
        #expect(capture.requests.filter { $0.url?.path == "/fixture" }.count == 2)
        await service.stop(connectionID: connection.id)
    }

    @Test(arguments: ["slack", "discord"])
    func attachmentURLWithUserInfoIsRejectedBeforeNetworkRequest(platform: String) async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            switch request.url?.path {
            case "/api/auth.test": return try channelResponse(request, json: ["ok": true, "user_id": "SELF"])
            case "/api/conversations.history": return try channelResponse(request, json: ["ok": true, "messages": [[
                "ts": "1.000000", "user": "U", "text": "one",
                "files": [["name": "file.txt", "size": 1, "url_private_download": "https://user:pass@files.slack.com/fixture"]]]]])
            case "/api/v10/users/@me": return try channelResponse(request, json: ["id": "SELF", "username": "Fixture"])
            case "/api/v10/channels/C1/messages": return try channelResponse(request, json: [[
                "id": "1001", "content": "one", "timestamp": "2026-08-28T00:00:00Z", "author": ["id": "U"],
                "attachments": [["filename": "file.txt", "size": 1, "url": "https://user:pass@cdn.discordapp.com/fixture"]]]])
            default: Issue.record("Unexpected file request"); throw URLError(.unsupportedURL)
            }
        }
        let ingest: ChannelBlobIngestor = { data, filename, mime in casAttachment(data, filename: filename, mimeType: mime) }
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
            : DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }, ingestBlob: ingest)
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: platform == "slack" ? "0.000000" : "1000")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        do {
            _ = try await iterator.next()
            Issue.record("Expected the user-info URL to be rejected")
        } catch RESTChannelConnectorError.unsafeRemoteURL { }
        #expect(!capture.requests.contains { $0.url?.path == "/fixture" })
    }

    @Test(arguments: ["slack", "discord"])
    func channelCredentialsNeverFollowAnHTTPRedirect(platform: String) async throws {
        let capture = RequestCapture(); RedirectChannelURLProtocol.capture = capture
        defer { RedirectChannelURLProtocol.capture = nil }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [RedirectChannelURLProtocol.self]
        let session = URLSession(configuration: configuration); defer { session.invalidateAndCancel() }
        let connection = ChannelConnection(connectorID: platform, displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture")
        let connector: any ChannelConnector = platform == "slack"
            ? SlackChannelConnector(session: session, resolveSecret: { _ in "fixture-token" })
            : DiscordChannelConnector(session: session, resolveSecret: { _ in "fixture-token" })
        do {
            _ = try await connector.profile(connection: connection)
            Issue.record("Expected the redirect response to be rejected")
        } catch RESTChannelConnectorError.invalidResponse where platform == "slack" {
        } catch RESTChannelConnectorError.remote where platform == "discord" {
        } catch {
            Issue.record("Unexpected redirect error: \(error)")
        }
        #expect(capture.requests.count == 1)
        #expect(!capture.requests.contains { $0.url?.host == "untrusted.example" })
    }
    @Test(arguments: ["slack", "discord"])
    func webPDownloadUsesCapturedBytesNotTheAdvertisedMIMEOrFilename(platform: String) async throws {
        let bytes = try #require(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TBAAAAAvF8ACAAcQ/S9g/wMR0f8A"))
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.host == "files.slack.com" || request.url?.host == "cdn.discordapp.com" {
                return channelDataResponse(request, headers: ["Content-Type": "text/html"], data: bytes)
            }
            switch request.url?.path {
            case "/api/auth.test":
                return try channelResponse(request, json: ["ok": true, "user_id": "SELF", "team_id": "T1"])
            case "/api/conversations.history":
                return try channelResponse(request, json: ["ok": true, "messages": [[
                    "ts": "1725000000.000100", "user": "REMOTE", "text": "Current image",
                    "files": [["name": "misleading.txt", "mimetype": "text/html", "size": bytes.count,
                        "url_private_download": "https://files.slack.com/files-pri/T1-F1/misleading.txt"]]
                ]]])
            case "/api/v10/users/@me":
                return try channelResponse(request, json: ["id": "SELF", "username": "Offline", "bot": true])
            case "/api/v10/channels/C1/messages":
                return try channelResponse(request, json: [[
                    "id": "1200000000000000001", "content": "Current image", "timestamp": "2026-08-28T00:00:00Z",
                    "author": ["id": "REMOTE", "username": "Remote human"],
                    "attachments": [["id": "A1", "filename": "misleading.txt", "content_type": "text/html",
                        "size": bytes.count, "url": "https://cdn.discordapp.com/attachments/C1/A1/misleading.txt"]]
                ]])
            default: throw URLError(.unsupportedURL)
            }
        }
        let ingest: ChannelBlobIngestor = { data, filename, mime in
            expectNoDifference(data, bytes)
            expectNoDifference(filename, "misleading.txt")
            expectNoDifference(mime, "image/webp")
            return casAttachment(data, filename: filename, mimeType: mime)
        }
        let connector: any ChannelConnector
        if platform == "slack" {
            connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60),
                resolveSecret: { _ in "offline-fixture-token" }, ingestBlob: ingest)
        } else {
            connector = DiscordChannelConnector(session: session, pollingInterval: .seconds(60),
                resolveSecret: { _ in "offline-fixture-token" }, ingestBlob: ingest)
        }
        let connection = ChannelConnection(connectorID: platform, displayName: "Offline", accountLabel: "C1",
            secretReference: "keychain://channels/offline-fixture")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        let envelope = try #require(try await iterator.next())
        expectNoDifference(envelope.attachments, [casAttachment(bytes, filename: "misleading.txt", mimeType: "image/webp")])
        #expect(capture.requests.allSatisfy { $0.method == "GET" })
        let download = try #require(capture.requests.first { ["files.slack.com", "cdn.discordapp.com"].contains($0.url?.host ?? "") })
        expectNoDifference(download.header("Authorization"), platform == "slack" ? "Bearer offline-fixture-token" : nil)
    }

    @Test(arguments: ["audio", "wrong-riff", "wrong-webp", "short"])
    func webPSniffingDoesNotPromoteOtherRIFFOrTruncatedHeaders(fault: String) throws {
        var bytes = try #require(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TBAAAAAvF8ACAAcQ/S9g/wMR0f8A"))
        switch fault {
        case "audio": bytes.replaceSubrange(8..<12, with: "WAVE".utf8)
        case "wrong-riff": bytes[0] = 0
        case "wrong-webp": bytes[8] = 0
        case "short": bytes = Data(bytes.prefix(11))
        default: break
        }
        #expect(ChannelAttachmentPolicy.detectedMIMEType(bytes) != "image/webp")
    }

    private func sandbox() throws -> (URL, ChannelService, ChannelConnection, ConnectorProbe) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let probe = ConnectorProbe()
        let connection = ChannelConnection(connectorID: "probe", displayName: "Workspace", secretReference: "keychain://channels/probe-token")
        return (root, service, connection, probe)
    }

    @Test func metadataRejectsInlineSecretsAndInboundDedupesAcrossRestart() async throws {
        let (root, service, connection, _) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        await #expect(throws: ChannelServiceError.invalidConnection) {
            _ = try await service.saveConnection(.init(connectorID: "probe", displayName: "bad", secretReference: "plaintext-token"))
        }
        _ = try await service.saveConnection(connection)
        let envelope = ChannelEnvelope(
            connectionID: connection.id,
            externalEventID: "event-1",
            address: .init(platform: "probe", channelID: "general", threadID: "thread"),
            senderID: "u1", senderDisplayName: "Alice", text: "hello", cursor: "cursor-1"
        )
        #expect(try await service.ingest(envelope))
        #expect(try await service.ingest(envelope) == false)
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(try await reopened.ingest(envelope) == false)
        #expect(await reopened.connections().first?.cursor == "cursor-1")
        #expect(await reopened.inboundEvents().first?.senderDisplayName == "Alice")
    }

    @Test func sourceCompatibleAddressShapingLabelsAndManifests() {
        #expect(ChannelAddressParser.parse(" slack : C123:thread ") == .init(platform: "slack", channelID: "C123:thread"))
        #expect(ChannelAddressParser.parse("x") == nil)
        #expect(ChannelAddressParser.parse(":x") == nil)
        #expect(ChannelAddressParser.parse("x:") == nil)
        #expect(ChannelMessageShaper.shape(text: "hi", imageURL: "u") == .image(url: "u", caption: "hi"))
        #expect(ChannelMessageShaper.shape(text: nil, attachmentURL: "", alt: "a") == .text("a"))
        #expect(ChannelMessageShaper.shape(text: "") == nil)
        #expect(ChannelCompatibility.normalizedLabel("  A\n B\t C ", platform: "slack") == "A B C")
        #expect(ChannelCompatibility.normalizedLabel("", platform: "slack") == "Slack")
        #expect(BuiltInChannelManifests.all.allSatisfy { $0.availability == .available })
    }

    @Test func outboundRetriesWithStableIdempotencyAndEventuallyDelivers() async throws {
        let (root, service, connection, probe) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        await service.register(ProbeConnector(probe: probe))
        _ = try await service.saveConnection(connection)
        await probe.configure(failUntil: 2)
        let key = UUID(), base = Date(timeIntervalSince1970: 1_000)
        let first = try await service.enqueue(.init(text: "hello"), to: .init(platform: "probe", channelID: "general"), connectionID: connection.id, idempotencyKey: key, at: base)
        let duplicate = try await service.enqueue(.init(text: " hello \n"), to: .init(platform: "probe", channelID: "general"), connectionID: connection.id, idempotencyKey: key, at: base)
        #expect(first.id == duplicate.id)
        await service.flush(now: base)
        await service.flush(now: base.addingTimeInterval(1))
        await service.flush(now: base.addingTimeInterval(3))
        #expect(await service.deliveries().first?.status == .delivered)
        #expect(await probe.attempts == 3)
        #expect(await Set(probe.keys) == [key])
        #expect(await service.failureWakes().isEmpty)
    }

    @Test func authExpiryDeadLettersAndCreatesDurableFailureWake() async throws {
        let (root, service, connection, probe) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        await service.register(ProbeConnector(probe: probe))
        _ = try await service.saveConnection(connection)
        await probe.configure(authExpired: true)
        _ = try await service.enqueue(.init(text: "hello"), to: .init(platform: "probe", channelID: "general"), connectionID: connection.id)
        await service.flush()
        #expect(await service.deliveries().first?.status == .deadLetter)
        let wakes = await service.failureWakes()
        #expect(wakes.count == 1)
        #expect(wakes[0].error.contains("expired"))
        let reopened = try ChannelService(storeURL: root.appending(path: "channels.json"))
        #expect(await reopened.failureWakes().count == 1)
        try await reopened.acknowledgeFailureWake(id: wakes[0].id)
        #expect(await reopened.failureWakes().isEmpty)
    }

    @Test func slackConnectorPollsMapsFilesAndSendsThreadRepliesWithBearerToken() async throws {
        let capture = RequestCapture()
        let fileData = Data("%PDF-safe Slack attachment".utf8)
        let session = mockedChannelSession { request in
            capture.append(request)
            switch request.url?.path {
            case "/api/auth.test":
                return try channelResponse(request, json: ["ok": true, "user_id": "SELF", "user": "Filicon", "team_id": "T1"])
            case "/api/conversations.history":
                return try channelResponse(request, json: [
                    "ok": true,
                    "messages": [[
                        "ts": "1725000000.000100", "thread_ts": "1724000000.000001",
                        "user": "U123", "username": "Alice", "text": "hello from Slack",
                        "files": [["id": "F1", "name": "design.pdf", "mimetype": "text/html", "size": fileData.count,
                                   "url_private_download": "https://files.slack.com/files-pri/T1-F1/design.pdf"]]
                    ]]
                ])
            case "/files-pri/T1-F1/design.pdf":
                return channelDataResponse(request, headers: ["Content-Type": "text/html"], data: fileData)
            case "/api/chat.postMessage":
                return try channelResponse(request, json: ["ok": true, "ts": "1725000001.000100"])
            default: throw URLError(.unsupportedURL)
            }
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { reference in
            #expect(reference == "keychain://channels/slack")
            return "xoxb-test"
        }, ingestBlob: { data, filename, mimeType in casAttachment(data, filename: filename, mimeType: mimeType) })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Slack", accountLabel: "C123", secretReference: "keychain://channels/slack")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        let event = try #require(try await iterator.next())
        #expect(event.externalEventID == "1725000000.000100")
        #expect(event.address == .init(platform: "slack", channelID: "C123", threadID: "1724000000.000001"))
        #expect(event.senderDisplayName == "Alice")
        #expect(event.attachments.first?.filename == "design.pdf")

        let key = UUID()
        try await connector.send(.init(text: "reply"), to: event.address, connection: connection, idempotencyKey: key)
        let sent = try #require(capture.requests.first(where: { $0.url?.path == "/api/chat.postMessage" }))
        #expect(sent.header("Authorization") == "Bearer xoxb-test")
        let body = try #require(sent.body)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(payload["channel"] as? String == "C123")
        #expect(payload["thread_ts"] as? String == "1724000000.000001")
        #expect(payload["client_msg_id"] as? String == key.uuidString)
    }

    @Test func slackConversationLookupUsesOwnedConnectionAndFollowsEmptyPages() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-lookup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let agent = UUID()
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/slack-lookup", agentID: agent,
            accountID: "TWORKSPACE", ownerAccountID: "owner")
        _ = try await service.saveConnection(connection)
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
            switch request.url?.path {
            case "/api/auth.test":
                return try channelResponse(request, json: ["ok": true, "team_id": "TWORKSPACE", "user_id": "UBOT"])
            case "/api/conversations.list":
                let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(query.contains(.init(name: "team_id", value: "TWORKSPACE")))
                #expect(query.contains(.init(name: "types", value: "public_channel,private_channel")))
                #expect(query.contains(.init(name: "exclude_archived", value: "true")))
                if query.contains(.init(name: "cursor", value: "next+/=")) {
                    #expect(request.url?.absoluteString.contains("cursor=next%2B/%3D") == true)
                    return try channelResponse(request, json: ["ok": true, "channels": [
                        ["id": "CARCHIVED", "name": "release", "is_archived": true],
                        ["id": "COTHER", "name": "release-notes"],
                        ["id": "GEXACT", "name": "release"]
                    ]])
                }
                return try channelResponse(request, json: ["ok": true, "channels": [],
                    "response_metadata": ["next_cursor": "next+/="]])
            default: throw URLError(.unsupportedURL)
            }
        }
        await service.register(SlackChannelConnector(session: session, resolveSecret: { reference in
            #expect(reference == connection.secretReference)
            return "fixture"
        }))

        await #expect(throws: SlackConversationLookupError.unavailable) {
            try await service.resolveSlackConversation(named: "#release", connectionID: connection.id, accountID: "other", agentID: agent)
        }
        await #expect(throws: SlackConversationLookupError.unavailable) {
            try await service.resolveSlackConversation(named: "#release", connectionID: connection.id, accountID: "owner", agentID: UUID())
        }
        #expect(capture.requests.isEmpty)
        #expect(try await service.resolveSlackConversation(named: " #release ", connectionID: connection.id, accountID: "owner", agentID: agent) == "GEXACT")
        #expect(capture.requests.count == 3)
        #expect(await service.connections() == [connection])
    }

    @Test(arguments: [SlackConversationLookupError.ambiguous, .workspaceChanged, .missingScope, .notFound])
    func slackConversationLookupRejectsUnverifiedMatches(expected: SlackConversationLookupError) async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" {
                let team = expected == .workspaceChanged ? "TOTHER" : "TWORKSPACE"
                return try channelResponse(request, json: ["ok": true, "team_id": team, "user_id": "UBOT"])
            }
            if expected == .missingScope {
                return try channelResponse(request, json: ["ok": false, "error": "missing_scope"])
            }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let first = !query.contains(.init(name: "cursor", value: "next"))
            let rows = expected == .ambiguous ? [["id": first ? "CONE" : "GTWO", "name": "release"]] : []
            return try channelResponse(request, json: ["ok": true, "channels": rows,
                "response_metadata": ["next_cursor": first ? "next" : ""]])
        }
        let connector = SlackChannelConnector(session: session, resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/slack-lookup", accountID: "TWORKSPACE")
        await #expect(throws: expected) {
            try await connector.conversationID(named: "#release", connection: connection)
        }
        if expected == .workspaceChanged { #expect(capture.requests.count == 1) }
    }

    @Test func slackChannelLookupScopesRequireOptIn() throws {
        let original = try ChannelOAuthConfiguration.slack(clientID: "fixture")
        let lookup = try ChannelOAuthConfiguration.slack(clientID: "fixture", channelLookup: true)
        #expect(Set(lookup.scopes).subtracting(original.scopes) == ["channels:read", "groups:read"])
        #expect(Set(original.scopes).isSubset(of: Set(lookup.scopes)))
    }

    @Test func slackConversationLookupDiscardsAResultAfterConnectionIsDisabled() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-lookup-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let agent = UUID()
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture",
            secretReference: "keychain://channels/slack-lookup", agentID: agent)
        _ = try await service.saveConnection(connection)
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" {
                return try channelResponse(request, json: ["ok": true, "team_id": "TWORKSPACE", "user_id": "UBOT"])
            }
            return try channelResponse(request, json: ["ok": true, "channels": [["id": "CEXACT", "name": "release"]]])
        }
        await service.register(SlackChannelConnector(session: session, resolveSecret: { _ in
            try await service.setConnectionEnabled(id: connection.id, enabled: false)
            return "fixture"
        }))
        await #expect(throws: SlackConversationLookupError.workspaceChanged) {
            try await service.resolveSlackConversation(named: "#release", connectionID: connection.id, accountID: "local", agentID: agent)
        }
    }

    @Test func slackPagesAreEmittedOldestFirstBeforeAdvancingCursor() async throws {
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let page = query.first(where: { $0.name == "cursor" })?.value
            let ids = page == nil ? ["4.000000", "3.000000"] : ["2.000000", "1.000000"]
            return try channelResponse(request, json: ["ok": true,
                "messages": ids.map { ["ts": $0, "user": "U", "text": $0] },
                "response_metadata": ["next_cursor": page == nil ? "older" : ""]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
                                           secretReference: "keychain://channels/fixture")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        let first = try #require(try await iterator.next())
        #expect(first.externalEventID == "1.000000")
    }

    @Test func backlogCollectorFallsBackToOldestBatchAtBothLimits() throws {
        for (bytes, records) in [(1_000_000, 2), (1, 10_000)] {
            var collector = ChannelBacklogCollector(byteBudget: bytes, recordBudget: records)
            for id in (1...150).reversed() { try collector.offer(id: "\(id)", payload: ["id": "\(id)"]) }
            try collector.offer(id: "1", payload: ["id": "duplicate"])
            let batches = collector.batches()
            #expect(batches.first.map(\.id) == (1...100).map(String.init))
            #expect(batches.rest.isEmpty)
        }
    }

    @Test func expiredBacklogIsDiscardedAndReleasesItsBudget() throws {
        let clock = BacklogTestClock(), start = clock.now
        var windows = ChannelBacklogWindows(now: { clock.now })
        var collector = ChannelBacklogCollector(byteBudget: 1_000_000, recordBudget: 1_000)
        for id in 1...205 { try collector.offer(id: "\(id)", payload: ["id": "\(id)"]) }
        let batches = collector.batches()
        windows.retain(batches.rest, channel: "C1", expires: start.advanced(by: .seconds(60)))
        #expect(windows.remainingRecords == ChannelBacklogCollector.maximumRecords - 105)
        #expect(windows.next(channel: "C1")?.map(\.id) == (101...200).map(String.init))
        clock.advance(.seconds(61))
        #expect(windows.next(channel: "C1")?.count == nil)
        #expect(windows.remainingRecords == ChannelBacklogCollector.maximumRecords)
        #expect(windows.remainingBytes == ChannelBacklogCollector.maximumBytes)
    }

    @Test(arguments: ["cycle", "oversized"])
    func invalidSlackPaginationFailsBeforeDeliveringAnyMessage(kind: String) async throws {
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            return try channelResponse(request, json: ["ok": true,
                "messages": [["ts": "1.000000", "user": "U", "text": "one"]],
                "response_metadata": ["next_cursor": kind == "cycle" ? "same" : String(repeating: "x", count: 4_097)]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
                                           secretReference: "keychain://channels/fixture")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        do {
            _ = try await iterator.next()
            Issue.record("Expected invalid pagination to fail")
        } catch RESTChannelConnectorError.invalidResponse { }
    }

    @Test func cachedBacklogDoesNotStarveAnotherChannel() async throws {
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let channel = query.first(where: { $0.name == "channel" })?.value
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let total = channel == "C1" ? 205 : 1
            let values = Array((1...total).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": offset + page.count < values.count ? String(offset + page.count) : ""]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1,C2",
                                           secretReference: "keychain://channels/fixture", cursor: "0.000000")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        var channels: [String] = []
        for _ in 0..<206 { channels.append(try #require(try await iterator.next()).address.channelID) }
        #expect(channels.prefix(100).allSatisfy { $0 == "C1" })
        #expect(channels[100] == "C2")
        #expect(channels.dropFirst(101).allSatisfy { $0 == "C1" })
    }

    @Test func listenerStoresIndependentChannelProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-independent-cursor-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let channel = query.first(where: { $0.name == "channel" })?.value
            let id = channel == "C1" ? "100.000000" : "50.000000"
            return try channelResponse(request, json: ["ok": true, "messages": [["ts": id, "user": "U", "text": id]]])
        }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1,C2",
                                           secretReference: "keychain://channels/fixture")
        try await service.saveConnection(connection)
        await service.register(SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }))
        let probe = EventBatchProbeForChannelCursor()
        try await service.start(connectionID: connection.id) { event in
            await service.stop(connectionID: connection.id)
            await probe.record(event)
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.events.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.events.first?.address.channelID == "C1")
        let raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let connections = try #require(raw["connections"] as? [[String: Any]])
        let cursors = try #require(connections.first?["channelCursors"] as? [String: String])
        #expect(cursors["C1"] == "100.000000")
        #expect(cursors["C2"] == nil)
        let reopened = try ChannelService(storeURL: file)
        let restored = try #require(await reopened.connections().first)
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        var iterator = connector.inbound(connection: restored).makeAsyncIterator()
        let laterChannel = try #require(try await iterator.next())
        #expect(laterChannel.address.channelID == "C2")
        #expect(laterChannel.externalEventID == "50.000000")
    }

    @Test func identicalSlackTimestampsInDifferentChannelsRemainDistinct() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-scoped-identity-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1,C2",
                                           secretReference: "keychain://channels/fixture")
        try await service.saveConnection(connection)
        func event(_ channel: String, scoped: Bool?) -> ChannelEnvelope {
            .init(connectionID: connection.id, externalEventID: "1.000000", address: .init(platform: "slack", channelID: channel),
                senderID: "U", senderDisplayName: "Fixture", text: "hello", cursor: "1.000000", channelScopedIdentity: scoped)
        }
        #expect(try await service.ingest(event("C1", scoped: nil)))
        #expect(try await !service.ingest(event("C1", scoped: true)))
        #expect(try await service.ingest(event("C2", scoped: true)))
        #expect(event("C1", scoped: true).id != event("C2", scoped: true).id)
        #expect(event("C1", scoped: true).automationEventID != event("C2", scoped: true).automationEventID)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundEvents().count == 2)
    }

    @Test func connectionEditsPreserveProgressForTheSameSource() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-cursor-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        var connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "10.000000")
        try await service.saveConnection(connection)
        connection.accountLabel = "C1,C2"
        try await service.saveConnection(connection)
        var current = try #require(await service.connections().first)
        #expect(current.channelCursors == ["C1": "10.000000"])
        let event = ChannelEnvelope(connectionID: connection.id, externalEventID: "15.000000",
            address: .init(platform: "slack", channelID: "C2"), senderID: "U", senderDisplayName: "Fixture", text: "hello",
            cursor: "15.000000", channelScopedIdentity: true)
        #expect(try await service.ingest(event))
        connection.displayName = "Updated"
        try await service.saveConnection(connection)
        current = try #require(await service.connections().first)
        #expect(current.channelCursors == ["C1": "10.000000", "C2": "15.000000"])
        let older = ChannelEnvelope(connectionID: connection.id, externalEventID: "12.000000", address: event.address,
            senderID: "U", senderDisplayName: "Fixture", text: "older", cursor: "12.000000", channelScopedIdentity: true)
        #expect(try await service.ingest(older))
        #expect(await service.connections().first?.channelCursors?["C2"] == "15.000000")
        connection.accountID = "different-workspace"
        try await service.saveConnection(connection)
        current = try #require(await service.connections().first)
        #expect(current.cursor == nil && current.channelCursors == nil)
    }

    @Test func malformedScopedCursorCannotReplaceTheStore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-cursor-invalid-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        var connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture")
        try await service.saveConnection(connection)
        let before = try Data(contentsOf: file)
        let invalid = ChannelEnvelope(connectionID: connection.id, externalEventID: "not-a-timestamp",
            address: .init(platform: "slack", channelID: "C1"), senderID: "U", senderDisplayName: "Fixture", text: "hello",
            cursor: "not-a-timestamp", channelScopedIdentity: true)
        await #expect(throws: ChannelServiceError.invalidEnvelope) { try await service.ingest(invalid) }
        connection.channelCursors = ["C1": "not-a-timestamp"]
        await #expect(throws: ChannelServiceError.invalidConnection) { try await service.saveConnection(connection) }
        #expect(try Data(contentsOf: file) == before)
        let reopened = try ChannelService(storeURL: file)
        #expect(await reopened.inboundEvents().isEmpty)
        var raw = try #require(JSONSerialization.jsonObject(with: before) as? [String: Any])
        var connections = try #require(raw["connections"] as? [[String: Any]])
        connections[0]["channelCursors"] = NSNull(); raw["connections"] = connections
        let malformed = try JSONSerialization.data(withJSONObject: raw)
        try malformed.write(to: file, options: .atomic)
        #expect(throws: ChannelServiceError.invalidEnvelope) { _ = try ChannelService(storeURL: file) }
        #expect(try Data(contentsOf: file) == malformed)
    }

    @Test func slackBacklogAcrossPagesIsEmittedInOrder() async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let values = Array((1...205).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            let next = offset + page.count < values.count ? String(offset + page.count) : ""
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": next]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
                                           secretReference: "keychain://channels/fixture", cursor: "0.000000")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        var ids: [String] = []
        for _ in 0..<205 { ids.append(try #require(try await iterator.next()).externalEventID) }
        #expect(ids == (1...205).map { "\($0).000000" })
        #expect(capture.requests.filter { $0.url?.path == "/api/conversations.history" }.count == 3)
    }

    @Test func largeBacklogIsScannedOnceAndDeliveredInOrder() async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let values = Array((1...2_000).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": offset + page.count < values.count ? String(offset + page.count) : ""]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        let probe = EventBatchProbeForChannelCursor()
        do {
            try await connector.consumeInbound(connection: connection) { event in
                if await probe.record(event) == 2_000 { throw BacklogFixtureComplete.complete }
            }
            Issue.record("Expected the fixture to stop after 2,000 events")
        } catch BacklogFixtureComplete.complete { }
        #expect(await probe.events.map(\.externalEventID) == (1...2_000).map { "\($0).000000" })
        #expect(capture.requests.filter { $0.url?.path == "/api/conversations.history" }.count == 20)
    }

    @Test func interruptedCachedBacklogRestartsFromDurableCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-cached-restart-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = mockedChannelSession { request in
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let values = Array((1...205).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": offset + page.count < values.count ? String(offset + page.count) : ""]])
        }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        try await service.saveConnection(connection)
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        await service.register(connector)
        let before = EventBatchProbeForChannelCursor()
        try await service.start(connectionID: connection.id) { event in
            if await before.record(event) == 55 { await service.stop(connectionID: connection.id) }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while await before.events.count < 55, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await before.events.map(\.externalEventID) == (1...55).map { "\($0).000000" })
        let reopened = try ChannelService(storeURL: file)
        let restored = try #require(await reopened.connections().first)
        #expect(restored.channelCursors?["C1"] == "55.000000")
        let after = EventBatchProbeForChannelCursor()
        do {
            try await connector.consumeInbound(connection: restored) { event in
                if await after.record(event) == 150 { throw BacklogFixtureComplete.complete }
            }
            Issue.record("Expected the fixture to stop after the remaining events")
        } catch BacklogFixtureComplete.complete { }
        #expect(await after.events.map(\.externalEventID) == (56...205).map { "\($0).000000" })
    }

    @Test func actualListenerStopsPollingWhileHostIsProcessing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-backpressure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let values = Array((1...205).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": offset + page.count < values.count ? String(offset + page.count) : ""]])
        }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        try await service.saveConnection(connection)
        await service.register(SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }))
        let gate = ChannelBackpressureGate()
        try await service.start(connectionID: connection.id) { _ in await gate.wait() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.entered)
        try await Task.sleep(for: .milliseconds(250))
        let polls = capture.requests.filter { $0.url?.path == "/api/conversations.history" }
        #expect(polls.count == 3)
        #expect(await service.inboundEvents().count == 1)
        await service.stop(connectionID: connection.id)
        await gate.release()
    }

    @Test func directSlowStreamDeliversAllEventsWithoutReadAhead() async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let offset = Int(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let values = Array((1...300).filter { $0 > oldest }.reversed())
            let page = Array(values.dropFirst(offset).prefix(100))
            return try channelResponse(request, json: ["ok": true,
                "messages": page.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] },
                "response_metadata": ["next_cursor": offset + page.count < values.count ? String(offset + page.count) : ""]])
        }
        let connector = SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        let stream = connector.inbound(connection: connection)
        var iterator = stream.makeAsyncIterator(), ids: [String] = []
        ids.append(try #require(try await iterator.next()).externalEventID)
        try await Task.sleep(for: .milliseconds(250))
        #expect(capture.requests.filter { $0.url?.path == "/api/conversations.history" }.count == 3)
        for _ in 1..<300 { ids.append(try #require(try await iterator.next()).externalEventID) }
        #expect(ids == (1...300).map { "\($0).000000" })
    }

    @Test func droppingDemandStreamCancelsItsSuspendedProducer() async throws {
        let probe = DemandLifecycleProbe(), connectionID = UUID()
        func readOne() async throws {
            let stream = ChannelDemandStream { receive in
                do {
                    for index in 1...10_000 {
                        await probe.record()
                        try await receive(.init(connectionID: connectionID, externalEventID: "\(index)",
                            address: .init(platform: "fixture", channelID: "C1"), senderID: "U", senderDisplayName: "Fixture", text: "hello"))
                    }
                } catch {
                    await probe.finish()
                    throw error
                }
            }.stream()
            var iterator = stream.makeAsyncIterator()
            #expect(try await iterator.next()?.externalEventID == "1")
        }
        try await readOne()
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await probe.stopped), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.stopped)
        #expect(await probe.produced == 1)
    }

    @Test func demandStreamPropagatesProducerErrorsAfterTheLastEvent() async throws {
        let event = ChannelEnvelope(connectionID: UUID(), externalEventID: "1", address: .init(platform: "fixture", channelID: "C1"),
                                    senderID: "U", senderDisplayName: "Fixture", text: "hello")
        let stream = ChannelDemandStream { receive in
            try await receive(event)
            throw BacklogFixtureComplete.complete
        }.stream()
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next()?.externalEventID == "1")
        do {
            _ = try await iterator.next()
            Issue.record("Expected the producer error")
        } catch BacklogFixtureComplete.complete { }
    }

    @Test func cancellingDemandWhileWaitingStopsTheProducer() async throws {
        let probe = DemandLifecycleProbe()
        let stream = ChannelDemandStream { _ in
            await probe.record()
            do { try await Task.sleep(for: .seconds(60)) }
            catch { await probe.finish(); throw error }
        }.stream()
        let consumer = Task { var iterator = stream.makeAsyncIterator(); return try await iterator.next() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.produced == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.produced == 1)
        consumer.cancel()
        await #expect(throws: CancellationError.self) { _ = try await consumer.value }
        while !(await probe.stopped), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.stopped)
    }

    @Test func discordListenerStopsPollingWhileHostIsProcessing() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "discord-backpressure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/v10/users/@me" { return try channelResponse(request, json: ["id": "SELF", "username": "fixture"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = Int(query.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
            let before = Int(query.first(where: { $0.name == "before" })?.value ?? "999999") ?? 999999
            let values = (1001...1205).filter { $0 > after && $0 < before }.reversed().prefix(100)
            return try channelResponse(request, json: values.map { ["id": "\($0)", "content": "\($0)",
                "timestamp": "2026-08-28T00:00:00Z", "author": ["id": "U", "username": "fixture"]] as [String: Any] })
        }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"))
        let connection = ChannelConnection(connectorID: "discord", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "1000")
        try await service.saveConnection(connection)
        await service.register(DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }))
        let gate = ChannelBackpressureGate()
        try await service.start(connectionID: connection.id) { _ in await gate.wait() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await gate.entered)
        try await Task.sleep(for: .milliseconds(250))
        #expect(capture.requests.filter { $0.url?.path == "/api/v10/channels/C1/messages" }.count == 3)
        #expect(await service.inboundEvents().count == 1)
        await service.stop(connectionID: connection.id)
        await gate.release()
    }

    @Test func listenerRecoversFromUncertainWriteUsingDurableCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-retry-cursor-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let oldest = Int((query.first(where: { $0.name == "oldest" })?.value ?? "0").split(separator: ".").first ?? "0") ?? 0
            let values = [2, 1].filter { $0 > oldest }
            return try channelResponse(request, json: ["ok": true,
                "messages": values.map { ["ts": "\($0).000000", "user": "U", "text": "\($0)"] }])
        }
        let fault = CursorPostWriteFault()
        let file = root.appending(path: "channels.json")
        let service = try ChannelService(storeURL: file, afterStoreWrite: { try fault.afterWrite() })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        try await service.saveConnection(connection)
        await service.register(SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }))
        let probe = EventBatchProbeForChannelCursor()
        fault.arm()
        try await service.start(connectionID: connection.id) { event in await probe.record(event) }
        let deadline = ContinuousClock.now + .seconds(6)
        while await probe.events.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.events.map(\.externalEventID) == ["2.000000"])
        #expect(await service.inboundEvents().map(\.externalEventID) == ["1.000000", "2.000000"])
        #expect(await service.connections().first?.channelCursors?["C1"] == "2.000000")
        let pending = try await service.pendingAutomationHandoffs(accountID: "local")
        #expect(pending.map(\.envelope.externalEventID) == ["1.000000", "2.000000"])
        await service.stop(connectionID: connection.id)
    }

    @Test func listenerRetriesTransientHTTPFailureWithoutLosingTheMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "channel-retry-http-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/auth.test" { return try channelResponse(request, json: ["ok": true, "user_id": "SELF"]) }
            let count = capture.requests.filter { $0.url?.path == "/api/conversations.history" }.count
            if count == 1 { return try channelResponse(request, status: 503, json: ["ok": false]) }
            return try channelResponse(request, json: ["ok": true, "messages": [["ts": "1.000000", "user": "U", "text": "one"]]])
        }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json"),
            inboundRetryDelay: { _ in try await Task.sleep(for: .milliseconds(10)) })
        let connection = ChannelConnection(connectorID: "slack", displayName: "Fixture", accountLabel: "C1",
            secretReference: "keychain://channels/fixture", cursor: "0.000000")
        try await service.saveConnection(connection)
        await service.register(SlackChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" }))
        let probe = EventBatchProbeForChannelCursor()
        try await service.start(connectionID: connection.id) { event in await probe.record(event) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await probe.events.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await probe.events.map(\.externalEventID) == ["1.000000"])
        #expect(capture.requests.filter { $0.url?.path == "/api/conversations.history" }.count == 2)
        #expect(await service.connections().first?.channelCursors?["C1"] == "1.000000")
        await service.stop(connectionID: connection.id)
    }

    @Test func discordBacklogAcrossPagesIsEmittedInOrder() async throws {
        let capture = RequestCapture()
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.url?.path == "/api/v10/users/@me" { return try channelResponse(request, json: ["id": "SELF", "username": "fixture"]) }
            let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
            let after = Int(query.first(where: { $0.name == "after" })?.value ?? "0") ?? 0
            let before = Int(query.first(where: { $0.name == "before" })?.value ?? "999999") ?? 999999
            let values = (1001...1205).filter { $0 > after && $0 < before }.reversed().prefix(100)
            return try channelResponse(request, json: values.map { ["id": "\($0)", "content": "\($0)",
                "timestamp": "2026-08-28T00:00:00Z", "author": ["id": "U", "username": "fixture"]] as [String: Any] })
        }
        let connector = DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "fixture" })
        let connection = ChannelConnection(connectorID: "discord", displayName: "Fixture", accountLabel: "C1",
                                           secretReference: "keychain://channels/fixture", cursor: "1000")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        var ids: [String] = []
        for _ in 0..<205 { ids.append(try #require(try await iterator.next()).externalEventID) }
        #expect(ids == (1001...1205).map(String.init))
        #expect(capture.requests.filter { $0.url?.path == "/api/v10/channels/C1/messages" }.count == 3)
    }

    @Test func discordConnectorUsesSnowflakeCursorAndRejectsExpiredBotToken() async throws {
        let capture = RequestCapture()
        let fileData = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1, 2, 3])
        let session = mockedChannelSession { request in
            capture.append(request)
            if request.httpMethod == "POST" { return try channelResponse(request, status: 401, json: ["message": "401: Unauthorized"]) }
            if request.url?.path == "/api/v10/users/@me" {
                return try channelResponse(request, json: ["id": "SELF", "username": "Filicon", "bot": true])
            }
            if request.url?.host == "cdn.discordapp.com" {
                return channelDataResponse(request, headers: ["Content-Type": "text/plain"], data: fileData)
            }
            return try channelResponse(request, json: [[
                "id": "1200000000000000001", "content": "hello from Discord",
                "timestamp": "2026-08-28T00:00:00Z",
                "author": ["id": "D1", "username": "Bob", "global_name": "Bobby"],
                "attachments": [["id": "A1", "filename": "photo.png", "content_type": "text/html", "size": fileData.count,
                                 "url": "https://cdn.discordapp.com/attachments/987/A1/photo.png"]]
            ]])
        }
        let connector = DiscordChannelConnector(session: session, pollingInterval: .seconds(60), resolveSecret: { _ in "discord-test" },
                                                ingestBlob: { data, filename, mimeType in casAttachment(data, filename: filename, mimeType: mimeType) })
        let connection = ChannelConnection(connectorID: "discord", displayName: "Discord", accountLabel: "987", secretReference: "keychain://channels/discord", cursor: "1200000000000000000")
        var iterator = connector.inbound(connection: connection).makeAsyncIterator()
        let event = try #require(try await iterator.next())
        #expect(event.cursor == "1200000000000000001")
        #expect(event.senderDisplayName == "Bobby")
        #expect(event.attachments.first?.mimeType == "image/png")
        let polled = try #require(capture.requests.first(where: { $0.method == "GET" && $0.url?.path.contains("/channels/987/messages") == true }))
        #expect(polled.header("Authorization") == "Bot discord-test")
        #expect(URLComponents(url: polled.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "after", value: "1200000000000000000")) == true)
        await #expect(throws: ChannelServiceError.self) {
            try await connector.send(.init(text: "reply"), to: event.address, connection: connection, idempotencyKey: UUID())
        }
    }

    @Test func oauthPKCEStateIsBoundExpiringSingleUseAndTokenOriginIsPinned() async throws {
        let session = mockedChannelSession { request in
            try channelResponse(request, json: ["access_token": "secret-access", "token_type": "Bearer"])
        }
        let configuration = try ChannelOAuthConfiguration.slack(clientID: "client")
        let redirect = URL(string: "http://127.0.0.1:45678/oauth/callback")!
        let coordinator = ChannelOAuthCoordinator(session: session)
        let pending = try await coordinator.begin(configuration: configuration, redirectURI: redirect)
        let query = URLComponents(url: pending.authorizationURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.first(where: { $0.name == "code_challenge_method" })?.value == "S256")
        #expect(query.first(where: { $0.name == "code_challenge" })?.value?.isEmpty == false)
        let callback = URL(string: "\(redirect.absoluteString)?code=once&state=\(pending.state)")!
        #expect(try await coordinator.complete(callbackURL: callback).accessToken == "secret-access")
        await #expect(throws: ChannelOAuthError.replayed) { _ = try await coordinator.complete(callbackURL: callback) }

        let other = try await coordinator.begin(configuration: configuration, redirectURI: redirect)
        let crossOrigin = URL(string: "http://localhost:45678/oauth/callback?code=x&state=\(other.state)")!
        await #expect(throws: ChannelOAuthError.invalidCallback) { _ = try await coordinator.complete(callbackURL: crossOrigin) }

        let clock = LockedDate(Date(timeIntervalSince1970: 10))
        let expiredCoordinator = ChannelOAuthCoordinator(session: session, now: { clock.value })
        let expired = try await expiredCoordinator.begin(configuration: configuration, redirectURI: redirect, lifetime: 1)
        clock.set(Date(timeIntervalSince1970: 12))
        await #expect(throws: ChannelOAuthError.expired) {
            _ = try await expiredCoordinator.complete(callbackURL: URL(string: "\(redirect.absoluteString)?code=x&state=\(expired.state)")!)
        }

        let redirectedSession = mockedChannelSession { request in
            let response = HTTPURLResponse(url: URL(string: "https://evil.example/token")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, try JSONSerialization.data(withJSONObject: ["access_token": "stolen"]))
        }
        let pinned = ChannelOAuthCoordinator(session: redirectedSession)
        let pinnedRequest = try await pinned.begin(configuration: configuration, redirectURI: redirect)
        await #expect(throws: ChannelOAuthError.insecureRedirect) {
            _ = try await pinned.complete(callbackURL: URL(string: "\(redirect.absoluteString)?code=x&state=\(pinnedRequest.state)")!)
        }
    }

    @Test func slackExternalUploadDiscordMultipartReactionsAnd429Retry() async throws {
        let capture = RequestCapture()
        let bytes = Data("attachment body".utf8)
        let attachment = casAttachment(bytes, filename: "notes.txt", mimeType: "text/plain")
        let retryLock = NSLock()
        nonisolated(unsafe) var reactionAttempts = 0
        let session = mockedChannelSession { request in
            capture.append(request)
            switch (request.url?.host, request.url?.path) {
            case ("slack.com", "/api/files.getUploadURLExternal"):
                return try channelResponse(request, json: ["ok": true, "upload_url": "https://files.slack.com/upload/v1", "file_id": "F1"])
            case ("files.slack.com", "/upload/v1"):
                return channelDataResponse(request, data: Data())
            case ("slack.com", "/api/files.completeUploadExternal"):
                return try channelResponse(request, json: ["ok": true])
            case ("discord.com", let path?) where path.contains("/reactions/"):
                let attempt = retryLock.withLock { reactionAttempts += 1; return reactionAttempts }
                if attempt == 1 { return channelDataResponse(request, status: 429, data: try JSONSerialization.data(withJSONObject: ["retry_after": 0.001])) }
                return channelDataResponse(request, status: 204, data: Data())
            case ("discord.com", _):
                return try channelResponse(request, json: ["id": "M1"])
            default: throw URLError(.unsupportedURL)
            }
        }
        let connection = ChannelConnection(connectorID: "slack", displayName: "Slack A", accountLabel: "C1", secretReference: "keychain://channels/slack-a")
        let slack = SlackChannelConnector(session: session, resolveSecret: { _ in "slack-token" }, readBlob: { _ in bytes })
        try await slack.send(.init(text: "with file", attachments: [attachment]), to: .init(platform: "slack", channelID: "C1", threadID: "T1"), connection: connection, idempotencyKey: UUID())
        #expect(capture.requests.contains { $0.url?.path == "/upload/v1" && $0.body == bytes })
        let completion = try #require(capture.requests.first { $0.url?.path == "/api/files.completeUploadExternal" })
        let completionBody = try #require(completion.body)
        let completionJSON = try #require(JSONSerialization.jsonObject(with: completionBody) as? [String: Any])
        #expect(completionJSON["thread_ts"] as? String == "T1")

        let discordConnection = ChannelConnection(connectorID: "discord", displayName: "Discord A", accountLabel: "D1", secretReference: "keychain://channels/discord-a")
        let discord = DiscordChannelConnector(session: session, resolveSecret: { _ in "discord-token" }, readBlob: { _ in bytes }, sleep: { _ in })
        try await discord.send(.init(text: "multipart", attachments: [attachment]), to: .init(platform: "discord", channelID: "D1"), connection: discordConnection, idempotencyKey: UUID())
        let multipart = try #require(capture.requests.first { $0.url?.path == "/api/v10/channels/D1/messages" })
        #expect(multipart.header("Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        #expect(try #require(multipart.body).range(of: bytes) != nil)
        try await discord.addReaction("✅", eventID: "M1", address: .init(platform: "discord", channelID: "D1"), connection: discordConnection)
        #expect(retryLock.withLock { reactionAttempts } == 2)
    }

    @Test func multipleAccountsRemainIndependent() async throws {
        let (root, service, _, _) = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let first = ChannelConnection(connectorID: "slack", displayName: "Team One", accountLabel: "C1", secretReference: "keychain://channels/slack-one", accountID: "T1")
        let second = ChannelConnection(connectorID: "slack", displayName: "Team Two", accountLabel: "C2", secretReference: "keychain://channels/slack-two", accountID: "T2")
        _ = try await service.saveConnection(first)
        _ = try await service.saveConnection(second)
        let values = await service.connections()
        #expect(values.count == 2)
        #expect(Set(values.map(\.secretReference)) == [first.secretReference, second.secretReference])
    }
}
