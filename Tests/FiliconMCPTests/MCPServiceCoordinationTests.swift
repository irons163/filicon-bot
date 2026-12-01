import Foundation
import XCTest
@testable import FiliconMCP

private actor CoordinatedMCPConnection: MCPConnectionHealthChecking {
    private var connectionGate: CheckedContinuation<Void, Never>?
    private var closeGate: CheckedContinuation<Void, Never>?
    private var callGate: CheckedContinuation<Void, Never>?
    private var pauseConnect: Bool
    private var pauseClose: Bool
    private var pauseCall: Bool
    private let failConnect: Bool
    private let failResources: Bool
    private(set) var enteredConnect = false
    private(set) var enteredClose = false
    private(set) var enteredCall = false
    private(set) var closeCount = 0
    private(set) var calls = 0
    private var healthError: MCPError?

    init(pauseConnect: Bool = false, pauseClose: Bool = false, pauseCall: Bool = false, failConnect: Bool = false, failResources: Bool = false) {
        self.pauseConnect = pauseConnect; self.pauseClose = pauseClose; self.pauseCall = pauseCall; self.failConnect = failConnect
        self.failResources = failResources
    }
    func connect() async throws {
        if pauseConnect { enteredConnect = true; await withCheckedContinuation { connectionGate = $0 } }
        if failConnect { throw MCPError.unavailable("synthetic old failure") }
    }
    func listTools() async throws -> [MCPToolDescriptor] {
        [.init(serverIdentifier: "mail", name: "send", description: nil, inputSchema: .object([:]))]
    }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult {
        calls += 1
        if pauseCall { enteredCall = true; await withCheckedContinuation { callGate = $0 } }
        return .init(content: [.init(type: "text", text: "sent")])
    }
    func listResources() async throws -> [MCPResourceDescriptor] { if failResources { throw MCPError.http(status: 404) }; return [] }
    func readResource(uri: String) async throws -> MCPResourceResult { if failResources { throw MCPError.http(status: 404) }; return .init(contents: []) }
    func close() async {
        closeCount += 1
        if pauseClose { enteredClose = true; await withCheckedContinuation { closeGate = $0 } }
    }
    func checkHealth() async throws { if let healthError { throw healthError } }
    func failHealth() { healthError = .toolCatalogChanged }
    func releaseConnect() { pauseConnect = false; connectionGate?.resume(); connectionGate = nil }
    func releaseClose() { pauseClose = false; closeGate?.resume(); closeGate = nil }
    func releaseCall() { pauseCall = false; callGate?.resume(); callGate = nil }
}

private struct CoordinatedMCPFactory: MCPConnectionFactory {
    let connection: CoordinatedMCPConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private actor SequencedMCPFactory: MCPConnectionFactory {
    private var remaining: [CoordinatedMCPConnection]
    private(set) var count = 0
    init(_ connections: [CoordinatedMCPConnection]) { remaining = connections }
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        count += 1
        guard !remaining.isEmpty else { throw MCPError.unavailable("Unexpected extra connection") }
        return remaining.removeFirst()
    }
}

final class MCPServiceCoordinationTests: XCTestCase {
    private func config(_ label: String, enabled: Bool = true) throws -> MCPServerConfig {
        try MCPServerConfig(identifier: "mail", displayName: label,
            transport: .streamableHTTP(url: URL(string: "https://example.test/\(label)")!, headerReferences: [:]), enabled: enabled)
    }
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<500 { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Timed out waiting for fixture")
    }

    func testCatalogReplacesConnectionRetiredByBackgroundNotification() async throws {
        let old = CoordinatedMCPConnection(), new = CoordinatedMCPConnection()
        let service = MCPService(factory: SequencedMCPFactory([old, new]))
        try await service.replaceConfigs([config("old")])
        let first = await service.catalog(), version = try XCTUnwrap(first.configurationVersions["mail"])
        await old.failHealth()
        let second = await service.catalog()
        XCTAssertNotEqual(second.configurationVersions["mail"], version)
        let closed = await old.closeCount
        XCTAssertEqual(closed, 1)
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), expectedConfigurationVersion: version)
            XCTFail("The previous catalog approval must not survive background retirement")
        } catch {}
        let calls = await new.calls
        XCTAssertEqual(calls, 0)
    }

    func testExpiredSessionDuringResourceAccessRequiresFreshDiscovery() async throws {
        for read in [false, true] {
            let old = CoordinatedMCPConnection(failResources: true), new = CoordinatedMCPConnection()
            let factory = SequencedMCPFactory([old, new]), service = MCPService(factory: factory)
            try await service.replaceConfigs([config("old")])
            let original = await service.catalog()
            let previous = try XCTUnwrap(original.configurationVersions["mail"])
            do {
                if read { _ = try await service.readResource(server: "mail", uri: "fixture://resource") }
                else { _ = try await service.listResources(server: "mail") }
                XCTFail("Expired session must fail")
            } catch { XCTAssertEqual(error as? MCPError, .http(status: 404)) }
            let fresh = await service.catalog()
            XCTAssertNotEqual(fresh.configurationVersions["mail"], previous)
            let closed = await old.closeCount, count = await factory.count
            XCTAssertEqual(closed, 1); XCTAssertEqual(count, 2)
            do {
                _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]), expectedConfigurationVersion: previous)
                XCTFail("Approval for the expired catalog must not dispatch")
            } catch {}
            let calls = await new.calls
            XCTAssertEqual(calls, 0)
        }
    }

    func testOldCatalogCannotDispatchAfterRediscoveryWithSameConfiguration() async throws {
        let old = CoordinatedMCPConnection(), new = CoordinatedMCPConnection()
        let service = MCPService(factory: SequencedMCPFactory([old, new]))
        try await service.replaceConfigs([config("old")])
        let first = await service.catalog()
        let oldVersion = try XCTUnwrap(first.configurationVersions["mail"])
        await service.refresh()
        let second = await service.catalog()
        let newVersion = try XCTUnwrap(second.configurationVersions["mail"])
        XCTAssertNotEqual(oldVersion, newVersion)
        do {
            _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]),
                                           expectedConfigurationVersion: oldVersion)
            XCTFail("A catalog from the previous connection must not dispatch")
        } catch {}
        let calls = await new.calls
        XCTAssertEqual(calls, 0)
        _ = try await service.callTool(server: "mail", name: "send", arguments: .object([:]),
                                       expectedConfigurationVersion: newVersion)
        let newCalls = await new.calls
        XCTAssertEqual(newCalls, 1)
    }

    func testRemovedServerDoesNotPublishLateConnectionOrDispatchTool() async throws {
        let connection = CoordinatedMCPConnection(pauseConnect: true)
        let service = MCPService(factory: CoordinatedMCPFactory(connection: connection))
        try await service.replaceConfigs([config("old")])
        let call = Task { try await service.callTool(server: "mail", name: "send", arguments: .object([:])) }
        defer { call.cancel(); Task { await connection.releaseConnect() } }
        try await wait { await connection.enteredConnect }
        try await service.replaceConfigs([])
        await connection.releaseConnect()
        do { _ = try await call.value; XCTFail("Removed server must not execute the tool") } catch {}
        let count = await connection.calls, closes = await connection.closeCount
        let catalog = await service.catalog()
        XCTAssertEqual(count, 0); XCTAssertGreaterThanOrEqual(closes, 1)
        XCTAssertTrue(catalog.tools.isEmpty); XCTAssertNil(catalog.statuses["mail"])
    }

    func testLateFailureDoesNotRestoreRemovedServerStatus() async throws {
        let connection = CoordinatedMCPConnection(pauseConnect: true, failConnect: true)
        let service = MCPService(factory: CoordinatedMCPFactory(connection: connection))
        try await service.replaceConfigs([config("old")])
        let catalog = Task { await service.catalog() }
        defer { catalog.cancel(); Task { await connection.releaseConnect() } }
        try await wait { await connection.enteredConnect }
        try await service.replaceConfigs([])
        await connection.releaseConnect()
        let result = await catalog.value
        XCTAssertNil(result.statuses["mail"]); XCTAssertTrue(result.tools.isEmpty)
    }

    func testOverlappingReplacementsKeepLatestConfiguration() async throws {
        let connection = CoordinatedMCPConnection(pauseClose: true)
        let service = MCPService(factory: CoordinatedMCPFactory(connection: connection))
        try await service.replaceConfigs([config("old")])
        _ = await service.catalog()
        let secondConfig = try config("second")
        let second = Task { try await service.replaceConfigs([secondConfig]) }
        defer { second.cancel(); Task { await connection.releaseClose() } }
        try await wait { await connection.enteredClose }
        let third = try config("third")
        try await service.replaceConfigs([third])
        await connection.releaseClose()
        try await second.value
        let result = await service.configsSnapshot()
        XCTAssertEqual(result, [third])
    }

    func testRemovedThenReaddedIdenticalConfigurationCannotAdoptOldFailure() async throws {
        let old = CoordinatedMCPConnection(pauseConnect: true, failConnect: true)
        let new = CoordinatedMCPConnection(), factory = SequencedMCPFactory([old, new])
        let service = MCPService(factory: factory), original = try config("old")
        try await service.replaceConfigs([original])
        let oldCatalog = Task { await service.catalog() }
        defer { oldCatalog.cancel(); Task { await old.releaseConnect() } }
        try await wait { await old.enteredConnect }
        try await service.replaceConfigs([])
        try await service.replaceConfigs([original])
        let current = await service.catalog()
        XCTAssertEqual(current.statuses["mail"], .connected)
        await old.releaseConnect()
        _ = await oldCatalog.value
        let final = await service.catalog(), oldClosed = await old.closeCount
        XCTAssertEqual(final.statuses["mail"], .connected)
        XCTAssertEqual(final.tools.map(\.name), ["send"])
        XCTAssertGreaterThanOrEqual(oldClosed, 1)
    }

    func testDisconnectAllInvalidatesPendingConnection() async throws {
        let old = CoordinatedMCPConnection(pauseConnect: true), new = CoordinatedMCPConnection()
        let service = MCPService(factory: SequencedMCPFactory([old, new]))
        try await service.replaceConfigs([config("old")])
        let pending = Task { try await service.callTool(server: "mail", name: "send", arguments: .object([:])) }
        defer { pending.cancel(); Task { await old.releaseConnect() } }
        try await wait { await old.enteredConnect }
        await service.disconnectAll()
        await old.releaseConnect()
        do { _ = try await pending.value; XCTFail("Disconnected pending call must not execute") } catch {}
        let calls = await old.calls, closes = await old.closeCount
        XCTAssertEqual(calls, 0); XCTAssertGreaterThanOrEqual(closes, 1)
        let current = await service.catalog()
        XCTAssertEqual(current.statuses["mail"], .connected)
    }

    func testRemovalRejectsResultFromAlreadyStartedToolCall() async throws {
        let connection = CoordinatedMCPConnection(pauseCall: true)
        let service = MCPService(factory: CoordinatedMCPFactory(connection: connection))
        try await service.replaceConfigs([config("old")])
        let call = Task { try await service.callTool(server: "mail", name: "send", arguments: .object([:])) }
        defer { call.cancel(); Task { await connection.releaseCall() } }
        try await wait { await connection.enteredCall }
        try await service.replaceConfigs([])
        await connection.releaseCall()
        do { _ = try await call.value; XCTFail("Result from removed server must be rejected") }
        catch { XCTAssertTrue(error.localizedDescription.contains("remote outcome may be unknown")) }
        let calls = await connection.calls
        XCTAssertEqual(calls, 1) // The remote action began before removal and cannot be recalled.
    }
}
