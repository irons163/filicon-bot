import Foundation
import XCTest
@testable import FiliconMCP

private actor BackgroundConnection: MCPConnectionRetirementObserving {
    let signal = MCPReplyFence()
    let label: String
    private(set) var closeCount = 0
    private var closeWaiter: CheckedContinuation<Void, Never>?
    private(set) var closing = false
    var holdClose: Bool
    let failConnect: Bool
    init(_ label: String, holdClose: Bool = false, failConnect: Bool = false) {
        self.label = label; self.holdClose = holdClose; self.failConnect = failConnect
    }
    func connect() async throws { if failConnect { throw MCPError.unavailable("Synthetic failure") } }
    func listTools() async throws -> [MCPToolDescriptor] { [.init(serverIdentifier: "fixture", name: label, description: nil, inputSchema: .object([:]))] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { .init(content: []) }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func retirementFence() async -> MCPReplyFence? { signal }
    func retire() { signal.invalidate() }
    func close() async {
        closeCount += 1; closing = true
        if holdClose { await withCheckedContinuation { closeWaiter = $0 } }
    }
    func releaseClose() { holdClose = false; closeWaiter?.resume(); closeWaiter = nil }
}

private actor BackgroundFactory: MCPConnectionFactory {
    var entries: [BackgroundConnection]
    private(set) var count = 0
    init(_ entries: [BackgroundConnection]) { self.entries = entries }
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        count += 1
        guard !entries.isEmpty else { throw MCPError.unavailable("No fixture connection") }
        return entries.removeFirst()
    }
}

final class MCPBackgroundCatalogTests: XCTestCase {
    private func config() throws -> MCPServerConfig {
        try MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))
    }
    func testAlreadyRevokedAuthorityDoesNotOpenConnection() async throws {
        let factory = BackgroundFactory([BackgroundConnection("send")]), service = MCPService(factory: factory)
        try await service.replaceConfigs([config()])
        let fence = MCPReplyFence(); fence.invalidate()
        do {
            _ = try await service.callTool(server: "fixture", name: "send", arguments: .object([:]),
                                           authority: MCPReplyAuthority().adding(fence))
            XCTFail("An already revoked call must not start discovery")
        } catch { XCTAssertEqual(error as? MCPError, .cancelled) }
        let count = await factory.count
        XCTAssertEqual(count, 0)
        await service.disconnectAll()
    }
    func testRetiredConnectionRediscoversWithoutAnotherCatalogRequest() async throws {
        let old = BackgroundConnection("old"), fresh = BackgroundConnection("new")
        let factory = BackgroundFactory([old, fresh]), service = MCPService(factory: factory)
        try await service.replaceConfigs([config()])
        let first = await service.catalog(), oldVersion = try XCTUnwrap(first.configurationVersions["fixture"])
        await old.retire()
        for _ in 0..<300 { if await factory.count == 2 { break }; try await Task.sleep(for: .milliseconds(10)) }
        let count = await factory.count
        XCTAssertEqual(count, 2)
        let next = await service.catalog()
        XCTAssertEqual(next.tools.map(\.name), ["new"])
        XCTAssertNotEqual(next.configurationVersions["fixture"], oldVersion)
        await service.disconnectAll()
    }
    func testRemovalDuringRetiredConnectionCloseDoesNotReconnect() async throws {
        let old = BackgroundConnection("old", holdClose: true), fresh = BackgroundConnection("new")
        let factory = BackgroundFactory([old, fresh]), service = MCPService(factory: factory)
        try await service.replaceConfigs([config()])
        _ = await service.catalog()
        await old.retire()
        for _ in 0..<300 { if await old.closing { break }; try await Task.sleep(for: .milliseconds(10)) }
        let closing = await old.closing
        XCTAssertTrue(closing)
        if !closing { await old.releaseClose(); try await service.replaceConfigs([]); return }
        try await service.replaceConfigs([])
        await old.releaseClose()
        try await Task.sleep(for: .milliseconds(100))
        let count = await factory.count
        XCTAssertEqual(count, 1)
        let snapshot = await service.catalog()
        XCTAssertTrue(snapshot.tools.isEmpty)
        await service.disconnectAll()
    }

    func testFailedBackgroundReconnectRetriesAndPublishesFreshCatalog() async throws {
        let old = BackgroundConnection("old"), failing = BackgroundConnection("failure", failConnect: true), fresh = BackgroundConnection("new")
        let events = BackgroundEvents(), factory = BackgroundFactory([old, failing, fresh])
        let service = MCPService(factory: factory, onBackgroundCatalogChange: { events.append($0) })
        try await service.replaceConfigs([config()])
        let first = await service.catalog(), oldVersion = try XCTUnwrap(first.configurationVersions["fixture"])
        await old.retire()
        for _ in 0..<400 {
            if events.snapshot().contains(where: { $0.snapshot.tools.map(\.name) == ["new"] }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let observed = events.snapshot()
        let count = await factory.count
        XCTAssertEqual(count, 3)
        XCTAssertEqual(observed.first?.retiredServerIdentifier, "fixture")
        XCTAssertEqual(observed.first?.retiredConfigurationVersion, oldVersion)
        XCTAssertEqual(observed.last?.snapshot.tools.map(\.name), ["new"])
        XCTAssertTrue(zip(observed, observed.dropFirst()).allSatisfy { $0.snapshot.revision < $1.snapshot.revision })
        await service.disconnectAll()
    }
}

private final class BackgroundEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [MCPBackgroundCatalogEvent] = []
    func append(_ event: MCPBackgroundCatalogEvent) { lock.lock(); defer { lock.unlock() }; events.append(event) }
    func snapshot() -> [MCPBackgroundCatalogEvent] { lock.lock(); defer { lock.unlock() }; return events }
}
