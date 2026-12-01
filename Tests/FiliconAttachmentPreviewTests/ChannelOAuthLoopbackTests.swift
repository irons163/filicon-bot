import Foundation
import Network
import Testing
import FiliconChannels
import FiliconAppServices
import FiliconDomain
@testable import Filicon

private final class ChannelOAuthTokenFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              ["slack.com", "discord.com"].contains(url.host ?? ""), request.httpMethod == "POST" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"access_token":"fixture-access","token_type":"Bearer"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class ChannelOAuthHeldTokenFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var continuation: AsyncStream<String>.Continuation?
    static func setEvents(_ continuation: AsyncStream<String>.Continuation?) { lock.withLock { self.continuation = continuation } }
    private static func emit(_ value: String) { _ = lock.withLock { continuation?.yield(value) } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.emit("started") }
    override func stopLoading() { Self.emit("stopped") }
}

private struct ChannelOAuthIsolatedConnector: ChannelConnector {
    let provider: String
    var descriptor: ChannelConnectorDescriptor { .init(id: provider, displayName: "Fixture", supportsAttachments: false) }
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func send(_ message: ChannelOutbound, to address: ChannelAddress,
              connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("The OAuth fixture must not send messages")
    }
}

private actor ChannelOAuthHandoffGate {
    private(set) var entered = false
    private var open = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !open { await withCheckedContinuation { waiter = $0 } } }
    func release() { open = true; waiter?.resume(); waiter = nil }
}

@MainActor private final class ChannelOAuthBrowserCapture {
    var urls: [URL] = []
    var finished = false
}

@Suite("Channel OAuth loopback callback")
struct ChannelOAuthLoopbackTests {
    @Test(.timeLimit(.minutes(1))) @MainActor func interruptedTokenExchangeCancelsTheActualSessionTask() async throws {
        for mode in ["cancel", "account"] {
            let root = TestScratch.directory.appending(path: "filicon-channel-oauth-exchange-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ChannelOAuthHeldTokenFixture.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let events = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(2))
            ChannelOAuthHeldTokenFixture.setEvents(events.continuation)
            defer { events.continuation.finish(); ChannelOAuthHeldTokenFixture.setEvents(nil) }
            let browser = ChannelOAuthBrowserCapture()
            let channels = try ChannelService(storeURL: root.appending(path: "channels.json"))
            let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
                channelOAuthBrowserOpener: { url in
                    guard let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                          let redirect = values.first(where: { $0.name == "redirect_uri" })?.value,
                          let state = values.first(where: { $0.name == "state" })?.value,
                          var callback = URLComponents(string: redirect) else { return false }
                    callback.queryItems = [.init(name: "code", value: "fixture"), .init(name: "state", value: state)]
                    guard let target = callback.url else { return false }
                    Task.detached { _ = try? await URLSession.shared.data(from: target) }
                    return true
                }, channelOAuthCoordinatorOverride: ChannelOAuthCoordinator(session: session), channelService: channels)
            let task = Task { @MainActor in
                await model.connectChannelOAuth(connectorID: "slack", clientID: "fixture", displayName: "Fixture", channelIDs: "fixture", agentID: nil)
                browser.finished = true
            }
            defer { task.cancel() }
            var iterator = events.stream.makeAsyncIterator()
            #expect(await iterator.next() == "started")
            if mode == "cancel" { task.cancel() }
            else { await model.cancelAutoReviewApprovals(nextAccountID: "other-account") }
            for _ in 0..<200 {
                if browser.finished { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let promptlyFinished = browser.finished
            if !promptlyFinished { session.invalidateAndCancel() }
            await task.value
            #expect(promptlyFinished, "Interrupted OAuth must cancel an in-flight token exchange")
            #expect(await iterator.next() == "stopped")
            #expect(await channels.connections().isEmpty)
            #expect(!model.channelOAuthInProgress)
        }
    }
    @Test(arguments: ["slack", "discord"])
    @MainActor func successfulChannelOAuthStillConnectsWithIsolatedProvider(provider: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-oauth-success-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChannelOAuthTokenFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let credentials = KeychainCredentialStore(service: "com.filicon.tests.channel-oauth.\(UUID())")
        let channels = try ChannelService(storeURL: root.appending(path: "channels.json"))
        await channels.register(ChannelOAuthIsolatedConnector(provider: provider))
        let browser = ChannelOAuthBrowserCapture()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            channelOAuthBrowserOpener: { url in
                browser.urls.append(url)
                guard let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let redirect = values.first(where: { $0.name == "redirect_uri" })?.value,
                      let state = values.first(where: { $0.name == "state" })?.value,
                      var callback = URLComponents(string: redirect) else { return false }
                callback.queryItems = [.init(name: "code", value: "fixture-code"), .init(name: "state", value: state)]
                guard let target = callback.url else { return false }
                Task.detached { _ = try? await URLSession.shared.data(from: target) }
                return true
            }, channelOAuthCoordinatorOverride: ChannelOAuthCoordinator(session: session),
            channelService: channels, credentialStoreOverride: credentials)
        await model.connectChannelOAuth(connectorID: provider, clientID: "fixture", displayName: "Fixture",
                                        channelIDs: "fixture", agentID: nil)
        #expect(browser.urls.count == 1)
        #expect(!model.channelOAuthInProgress)
        let connections = await channels.connections()
        let connection = try #require(connections.first)
        #expect(connections.count == 1)
        #expect(connection.connectorID == provider)
        #expect(connection.ownerAccountID == "local")
        let identifier = connection.secretReference.replacingOccurrences(of: "keychain://channels/", with: "")
        let reference = CredentialRef(providerID: ProviderID(rawValue: "channel.\(identifier)"))
        defer { Task { try? await credentials.remove(reference) } }
        #expect(try await credentials.value(for: reference) == "fixture-access")
    }
    @Test(arguments: ["cancel", "account"])
    @MainActor func revokedChannelOAuthCannotOpenBrowser(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-oauth-handoff-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = ChannelOAuthHandoffGate(), browser = ChannelOAuthBrowserCapture()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            channelOAuthBrowserOpener: { url in browser.urls.append(url); return false },
            channelOAuthBeforeBrowserHandoff: { await gate.wait() })
        let task = Task { @MainActor in
            await model.connectChannelOAuth(connectorID: "slack", clientID: "fixture", displayName: "Fixture", channelIDs: "fixture", agentID: nil)
        }
        defer { task.cancel(); Task { await gate.release() } }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await gate.entered)
        if mode == "cancel" { task.cancel() }
        else { await model.cancelAutoReviewApprovals(nextAccountID: "other-account") }
        await gate.release(); await task.value
        #expect(browser.urls.isEmpty)
        #expect(!model.channelOAuthInProgress)
    }

    @Test(arguments: ["cancel", "account"])
    @MainActor func interruptedChannelOAuthClosesCallbackPromptly(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-channel-oauth-callback-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let browser = ChannelOAuthBrowserCapture()
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false,
            channelOAuthBrowserOpener: { url in browser.urls.append(url); return true })
        let task = Task { @MainActor in
            await model.connectChannelOAuth(connectorID: "slack", clientID: "fixture", displayName: "Fixture", channelIDs: "fixture", agentID: nil)
            browser.finished = true
        }
        defer { task.cancel() }
        for _ in 0..<500 {
            if !browser.urls.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let authorization = try #require(browser.urls.first)
        let query = try #require(URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems)
        let redirect = try #require(query.first(where: { $0.name == "redirect_uri" })?.value)
        if mode == "cancel" { task.cancel() }
        else { await model.cancelAutoReviewApprovals(nextAccountID: "other-account") }
        for _ in 0..<200 {
            if browser.finished { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let promptlyFinished = browser.finished
        if !promptlyFinished {
            let callback = try #require(URL(string: redirect + "?code=cleanup&state=invalid"))
            _ = try? await URLSession.shared.data(from: callback)
        }
        await task.value
        #expect(promptlyFinished, "The callback wait should end when the attempt is interrupted")
        #expect(!model.channelOAuthInProgress)
        var request = URLRequest(url: try #require(URL(string: redirect + "?code=late&state=invalid")))
        request.timeoutInterval = 1
        do { _ = try await URLSession.shared.data(for: request); Issue.record("Callback listener remained open") }
        catch { }
    }
    @Test(.timeLimit(.minutes(1))) func cancellingWhileStartingDoesNotLeaveAListenerRunning() async throws {
        for _ in 0..<30 {
            let server = ChannelOAuthLoopbackServer()
            let start = Task { try await server.start() }
            server.cancel()
            let redirect = try? await start.value
            server.cancel()
            do {
                _ = try await server.waitForCallback(timeout: .seconds(1))
                Issue.record("A cancelled listener must not deliver a callback")
            } catch { }
            if let port = redirect?.port {
                try await Task.sleep(for: .milliseconds(100))
                let replacement = ChannelOAuthLoopbackServer()
                defer { replacement.cancel() }
                let value = try await replacement.start(port: UInt16(port))
                #expect(value.port == port, "A cancelled listener must release its port")
            }
        }
    }
    @Test @MainActor func appModelBootstrapPublishesTheRegisteredChannelDescriptors() async {
        let root = TestScratch.directory.appending(path: "filicon-channel-bootstrap-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root)
        for _ in 0..<20_000 where !model.isBootstrapped {
            await Task.yield()
        }

        #expect(model.isBootstrapped)
        #expect(Set(model.channelDescriptors.map(\.id)) == Set(["discord", "slack"]))
    }

    @Test func appChannelOAuthMappingUsesOnlyRegisteredProviderIDs() throws {
        // AppModel selects these configurations from the same connector IDs
        // exposed by the channel UI. Keep the mapping explicit and stable so
        // a renamed descriptor cannot silently send OAuth to another service.
        let configurations: [(id: String, configuration: ChannelOAuthConfiguration)] = [
            ("slack", try .slack(clientID: "client")),
            ("discord", try .discord(clientID: "client")),
        ]

        #expect(configurations.map(\.id) == ["slack", "discord"])
        #expect(configurations.map(\.configuration.providerID) == ["slack", "discord"])
        #expect(configurations.map(\.configuration.authorizationEndpoint.host) == ["slack.com", "discord.com"])
        #expect(configurations.map(\.configuration.tokenEndpoint.host) == ["slack.com", "discord.com"])
        #expect(configurations.allSatisfy { $0.configuration.authorizationEndpoint.scheme == "https" })
        #expect(configurations.allSatisfy { $0.configuration.tokenEndpoint.scheme == "https" })

        #expect(throws: ChannelOAuthError.unsupportedProvider) {
            try ChannelOAuthConfiguration(
                providerID: "not-a-connector",
                clientID: "client",
                authorizationEndpoint: URL(string: "https://slack.com/oauth/v2/authorize")!,
                tokenEndpoint: URL(string: "https://slack.com/api/oauth.v2.access")!,
                scopes: []
            )
        }
    }

    @Test func startsOnIPv4LoopbackWithAnEphemeralPort() async throws {
        let server = ChannelOAuthLoopbackServer()
        defer { server.cancel() }

        let redirect = try await server.start()

        #expect(redirect.scheme == "http")
        #expect(redirect.host == "127.0.0.1")
        #expect((redirect.port ?? 0) > 0)
        #expect(redirect.path == "/oauth/callback")
    }

    @Test func fixedIPv4PortCannotSilentlyFallBackWhenOccupied() async throws {
        let holder = ChannelOAuthLoopbackServer()
        defer { holder.cancel() }
        let reserved = try await holder.start()
        let port = UInt16(try #require(reserved.port))
        let contender = ChannelOAuthLoopbackServer()
        defer { contender.cancel() }
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { contender.cancel() }
        }
        defer { watchdog.cancel() }
        do {
            let unexpected = try await contender.start(port: port)
            Issue.record("Occupied fixed port unexpectedly opened: \(unexpected)")
        } catch { /* The requested port must never silently change. */ }
        holder.cancel()
        try await Task.sleep(for: .milliseconds(100))
        let fixed = ChannelOAuthLoopbackServer()
        defer { fixed.cancel() }
        let redirect = try await fixed.start(port: port)
        #expect(redirect.host == "127.0.0.1")
        #expect(redirect.port == Int(port))
        let callback = URL(string: "\(redirect.absoluteString)?code=once&state=test-state")!
        let callbackTask = Task { try await fixed.waitForCallback(timeout: .seconds(5)) }
        let response = try await RawLoopbackHTTPClient(request: getRequest(for: callback), url: redirect).run()
        #expect(statusCode(in: response) == 200)
        #expect(try await callbackTask.value == callback)
    }

    @Test func acceptsOneCallbackAndClosesTheListener() async throws {
        let server = ChannelOAuthLoopbackServer()
        defer { server.cancel() }
        let redirect = try await server.start()
        let callback = URL(string: "\(redirect.absoluteString)?code=once&state=test-state")!
        let callbackTask = Task { try await server.waitForCallback(timeout: .seconds(5)) }

        let response = try await RawLoopbackHTTPClient(request: getRequest(for: callback), url: redirect).run()
        #expect(statusCode(in: response) == 200)
        #expect(try await callbackTask.value == callback)
    }

    @Test func rejectsWrongPathAndFailsThePendingCallback() async throws {
        let server = ChannelOAuthLoopbackServer()
        defer { server.cancel() }
        let redirect = try await server.start()
        let wrongPath = URL(string: "http://127.0.0.1:\(redirect.port!)/oauth/other?code=x&state=y")!
        let callbackTask = Task { try await server.waitForCallback(timeout: .seconds(5)) }

        let response = try await RawLoopbackHTTPClient(request: getRequest(for: wrongPath), url: redirect).run()
        #expect(statusCode(in: response) == 400)
        do {
            _ = try await callbackTask.value
            Issue.record("A wrong callback path must not complete OAuth")
        } catch ChannelOAuthBrowserError.malformedCallback {
            // Expected: an unexpected path terminates this single-use listener.
        } catch {
            Issue.record("Unexpected callback error: \(error)")
        }
    }

    @Test func rejectsMalformedHTTPAndFailsThePendingCallback() async throws {
        let server = ChannelOAuthLoopbackServer()
        defer { server.cancel() }
        let redirect = try await server.start()
        let callbackTask = Task { try await server.waitForCallback(timeout: .seconds(5)) }

        let malformed = Data([0xff, 0xfe, 0x0d, 0x0a, 0x0d, 0x0a])
        let response = try await RawLoopbackHTTPClient(request: malformed, url: redirect).run()
        #expect(statusCode(in: response) == 400)
        do {
            _ = try await callbackTask.value
            Issue.record("Malformed HTTP must not complete OAuth")
        } catch ChannelOAuthBrowserError.malformedCallback {
            // Expected.
        } catch {
            Issue.record("Unexpected callback error: \(error)")
        }
    }

    @Test func rejectsOversizedHTTPBeforeAcceptingARequest() async throws {
        let server = ChannelOAuthLoopbackServer()
        defer { server.cancel() }
        let redirect = try await server.start()
        let callbackTask = Task { try await server.waitForCallback(timeout: .seconds(5)) }
        let requestLine = "GET /oauth/callback?payload=\(String(repeating: "x", count: 40_000)) HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"

        let response = try await RawLoopbackHTTPClient(request: Data(requestLine.utf8), url: redirect).run()
        #expect(statusCode(in: response) == 413)
        do {
            _ = try await callbackTask.value
            Issue.record("An oversized callback must not complete OAuth")
        } catch ChannelOAuthBrowserError.callbackTooLarge {
            // Expected.
        } catch {
            Issue.record("Unexpected callback error: \(error)")
        }
    }

    private func getRequest(for url: URL) -> Data {
        Data("GET \(url.path)?\(url.query ?? "") HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n".utf8)
    }

    private func statusCode(in response: Data) -> Int? {
        let firstLine = String(decoding: response, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        let fields = firstLine.split(separator: " ")
        return fields.count > 1 ? Int(fields[1]) : nil
    }
}

private final class RawLoopbackHTTPClient: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let queue = DispatchQueue(label: "filicon.tests.raw-loopback-http")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var response = Data()
    private var finished = false

    init(request: Data, url: URL) throws {
        guard let host = url.host, let rawPort = url.port,
              let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
            throw RawLoopbackHTTPError.invalidEndpoint
        }
        self.request = request
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
    }

    func run() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
            connection.start(queue: queue)
        }
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connection.send(content: request, completion: .contentProcessed { [weak self] error in
                if let error {
                    self?.finish(.failure(error))
                } else {
                    self?.receive()
                }
            })
        case .failed(let error):
            finish(.failure(error))
        case .cancelled:
            finish(.failure(RawLoopbackHTTPError.cancelled))
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let error {
                self.finish(.failure(error))
                return
            }
            if let data { self.response.append(data) }
            if self.response.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.finish(.success(self.response))
            } else if complete {
                self.finish(.failure(RawLoopbackHTTPError.noHTTPResponse))
            } else {
                self.receive()
            }
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        connection.cancel()
        continuation?.resume(with: result)
    }
}

private enum RawLoopbackHTTPError: Error {
    case invalidEndpoint
    case noHTTPResponse
    case cancelled
}
