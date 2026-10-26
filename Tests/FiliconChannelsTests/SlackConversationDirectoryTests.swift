import Foundation
import Testing
import CustomDump
@testable import FiliconChannels

private final class DirectoryURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = try #require(Self.respond)
            let result = try handler(request)
            client?.urlProtocol(self, didReceive: result.0, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.1); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
private final class DirectoryRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { storage.append(request) } }
    var requests: [URLRequest] { lock.withLock { storage } }
}
private actor DirectoryGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
private struct PausedDirectoryConnector: ChannelConnector {
    let gate: DirectoryGate
    let descriptor = ChannelConnectorDescriptor(id: "slack", displayName: "Fixture")
    func inbound(connection: ChannelConnection) -> AsyncThrowingStream<ChannelEnvelope, Error> { AsyncThrowingStream { $0.finish() } }
    func send(_ message: ChannelOutbound, to address: ChannelAddress, connection: ChannelConnection, idempotencyKey: UUID) async throws {
        Issue.record("Directory lookup attempted to send")
    }
    func conversations(connection: ChannelConnection) async throws -> [ChannelConversationInfo] {
        await gate.hold(); return [.init(id: "C123", name: "design")]
    }
}

@Suite("Connected Slack conversation directory", .serialized, .timeLimit(.minutes(1)))
struct SlackConversationDirectoryTests {
    private func connection(ids: String = "C123,G456,D789,C123") -> ChannelConnection {
        .init(connectorID: "slack", displayName: "Workspace fixture", accountLabel: ids,
              secretReference: "keychain://channels/fixture", ownerAccountID: "local")
    }
    private func connector(mode: String = "valid", capture: DirectoryRequests) -> SlackChannelConnector {
        DirectoryURLProtocol.respond = { request in
            capture.append(request)
            let url = try #require(request.url)
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "channel" }?.value
            var channel: [String: Any] = ["id": id ?? "", "name": id == "C123" ? "design" : "private-team",
                "is_channel": id == "C123", "is_group": id != "C123", "is_archived": false, "is_im": false, "is_mpim": false]
            if mode == "wrong-id" { channel["id"] = "COTHER" }
            if mode == "missing-name" { channel.removeValue(forKey: "name") }
            if mode == "control-name" { channel["name"] = "design\nforged" }
            if mode == "dm" { channel["is_im"] = true }
            if mode == "archived" { channel["is_archived"] = true }
            let payload: [String: Any] = mode == "missing-scope" ? ["ok": false, "error": "missing_scope"] : ["ok": true, "channel": channel]
            return (try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)),
                    try JSONSerialization.data(withJSONObject: payload))
        }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [DirectoryURLProtocol.self]
        return .init(session: URLSession(configuration: configuration), resolveSecret: { _ in "fixture-not-a-real-token" })
    }

    @Test func directoryReadsOnlyConfiguredChannelMetadataAndKeepsStorageUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-directory-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let connection = try await service.saveConnection(connection()), capture = DirectoryRequests()
        await service.register(connector(capture: capture))
        let before = try Data(contentsOf: file)
        let values = try await service.conversations(connectionID: connection.id, accountID: "local")
        expectNoDifference(values, [.init(id: "C123", name: "design"), .init(id: "G456", name: "private-team")])
        expectNoDifference(try Data(contentsOf: file), before)
        let requests = capture.requests
        expectNoDifference(requests.count, 2)
        #expect(requests.allSatisfy { $0.url?.path == "/api/conversations.info" && ($0.httpMethod == nil || $0.httpMethod == "GET")
            && $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-not-a-real-token" })
        #expect(!requests.contains { $0.url?.absoluteString.contains("D789") == true })
        let deliveries = await service.deliveries()
        expectNoDifference(deliveries, [])
    }

    @Test(arguments: ["wrong-id", "missing-name", "control-name", "dm", "missing-scope", "archived"])
    func unsafeOrUnavailableDirectoryNeverProducesAGuessedName(mode: String) async throws {
        let capture = DirectoryRequests(), reader = connector(mode: mode, capture: capture)
        if mode == "archived" {
            let values = try await reader.conversations(connection: connection(ids: "C123"))
            expectNoDifference(values, [])
        } else {
            await #expect(throws: (any Error).self) { try await reader.conversations(connection: connection(ids: "C123")) }
        }
    }

    @Test(arguments: ["disabled", "owner", "configuration-aba", "credentials", "connector", "cancel"])
    func changedConnectionAndCredentialEpochRejectLateDirectoryResults(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-directory-race-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file)
        let original = try await service.saveConnection(connection(ids: "C123")), gate = DirectoryGate()
        await service.register(PausedDirectoryConnector(gate: gate))
        let task = Task { try await service.conversations(connectionID: original.id, accountID: "local") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await gate.entered), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await gate.entered)
        if mode == "disabled" { var changed = original; changed.enabled = false; _ = try await service.saveConnection(changed) }
        if mode == "owner" { var changed = original; changed.ownerAccountID = "other"; _ = try await service.saveConnection(changed) }
        if mode == "configuration-aba" {
            var changed = original; changed.accountLabel = "COTHER"; _ = try await service.saveConnection(changed)
            _ = try await service.saveConnection(original)
        }
        if mode == "credentials" { try await service.commitCredential(connectionID: original.id) { _ in (result: (), changed: false) } }
        if mode == "connector" { await service.register(PausedDirectoryConnector(gate: gate)) }
        if mode == "cancel" { task.cancel() }
        let bytes = try Data(contentsOf: file)
        await gate.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        expectNoDifference(try Data(contentsOf: file), bytes)
    }

    @Test(arguments: ["", "#general", "C123,,G456", Array(repeating: "C123", count: 51).joined(separator: ",")])
    func invalidConfiguredScopesRejectBeforeNetwork(ids: String) async throws {
        let capture = DirectoryRequests(), reader = connector(capture: capture)
        await #expect(throws: (any Error).self) { try await reader.conversations(connection: connection(ids: ids)) }
        #expect(capture.requests.isEmpty)
    }

    @Test func exactNamesResolveInOneOwnedDirectoryReadAndProduceNoStoredAlias() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-name-resolution-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "channels.json"), service = try ChannelService(storeURL: file), owner = UUID()
        var connection = connection(ids: "C123,G456"); connection.agentID = owner
        _ = try await service.saveConnection(connection)
        let capture = DirectoryRequests(); await service.register(connector(capture: capture))
        let bytes = try Data(contentsOf: file)
        let values = try await service.resolveConversationNames(["#design", "#private-team", "#design"], agentID: owner, accountID: "local")
        expectNoDifference(values.map(\.requestedName), ["#design", "#private-team"])
        expectNoDifference(values.map(\.channelID), ["C123", "G456"])
        expectNoDifference(capture.requests.count, 2)
        expectNoDifference(try Data(contentsOf: file), bytes)
        try values[0].withValidResolution {}
        try await service.commitCredential(connectionID: connection.id) { _ in (result: (), changed: false) }
        #expect(throws: CancellationError.self) { try values[0].withValidResolution {} }
    }

    @Test(arguments: ["foreign-owner", "foreign-account", "disabled", "multiple", "missing", "unmatched"])
    func nameResolutionNeverBorrowsAnotherOwnerOrGuessesAConnection(mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "slack-name-ownership-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = try ChannelService(storeURL: root.appending(path: "channels.json")), owner = UUID()
        var configured = connection(ids: "C123"); configured.agentID = mode == "foreign-owner" ? UUID() : owner
        if mode == "foreign-account" { configured.ownerAccountID = "other" }
        if mode == "disabled" { configured.enabled = false }
        if mode != "missing" { _ = try await service.saveConnection(configured) }
        if mode == "multiple" {
            _ = try await service.saveConnection(.init(connectorID: "slack", displayName: "Second",
                accountLabel: "G456", secretReference: "keychain://channels/second", agentID: owner, ownerAccountID: "local"))
        }
        let capture = DirectoryRequests(); await service.register(connector(capture: capture))
        await #expect(throws: (any Error).self) {
            try await service.resolveConversationNames([mode == "unmatched" ? "#not-found" : "#design"], agentID: owner, accountID: "local")
        }
        #expect(capture.requests.count == (mode == "unmatched" ? 1 : 0))
    }
}
