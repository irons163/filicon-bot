import Foundation
import XCTest
@testable import FiliconMCP

private actor ResourceWatchGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !released { await withCheckedContinuation { waiter = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private actor ResourceWatchTransport: MCPGuardedTransport, MCPTransportContentChangeTracking {
    private var feed: MCPContentChangeFeed?
    private(set) var requests: [MCPRPCRequest] = []
    let advertised: Bool
    let gate: ResourceWatchGate?
    let gateURI: String?
    init(advertised: Bool = true, gate: ResourceWatchGate? = nil, gateURI: String? = nil) {
        self.advertised = advertised; self.gate = gate; self.gateURI = gateURI
    }
    func setContentChangeFeed(_ feed: MCPContentChangeFeed) async { self.feed = feed }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        requests.append(request)
        return try await reply(request)
    }
    private func reply(_ request: MCPRPCRequest) async throws -> MCPRPCResponse {
        if request.method == "initialize" {
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy),
                "capabilities": .object(["resources": .object(["subscribe": .bool(advertised)])])]))
        }
        guard ["resources/subscribe", "resources/unsubscribe"].contains(request.method) else {
            throw MCPError.unavailable("Unexpected fixture request")
        }
        if request.method == "resources/subscribe", let gate,
           gateURI.map({ request.params?.objectValue?["uri"] == .string($0) }) ?? true { await gate.wait() }
        return .init(id: request.id, result: .object([:]))
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit { requests.append(request) }
        return try await reply(request)
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func emit(uri: String) throws { try feed?.resourceUpdated(uri: uri) }
    func close() async {}
}

private actor UntrackedResourceWatchTransport: MCPGuardedTransport {
    let fixture = ResourceWatchTransport()
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await fixture.request(request, timeout: timeout)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try await fixture.request(request, timeout: timeout, authority: authority, serverRequestHandler: serverRequestHandler)
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async { await fixture.close() }
}

final class MCPResourceUpdateWatchTests: XCTestCase {
    func testUntrackedCustomTransportDoesNotClaimMonitoring() async throws {
        let transport = UntrackedResourceWatchTransport()
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let watch = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNil(watch)
        let requests = await transport.fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "resources/subscribe" })
        await client.close()
    }
    func testCancelledJoinDoesNotRemoveAnotherConsumersSubscription() async throws {
        let gate = ResourceWatchGate(), transport = ResourceWatchTransport(gate: gate, gateURI: "fixture://held")
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await gate.release(); await client.close() } }
        let initial = try await client.watchResource(uri: "fixture://one", authority: .init())
        let existing = try XCTUnwrap(initial)
        let holding = Task { try await client.watchResource(uri: "fixture://held", authority: .init()) }
        for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let joining = Task { try await client.watchResource(uri: "fixture://one", authority: .init()) }
        joining.cancel(); await gate.release()
        let held = try await holding.value
        do { _ = try await joining.value; XCTFail("Cancelled join must not be returned") } catch {}
        XCTAssertNoThrow(try MCPReplyAuthority().adding(existing.fence).commit {})
        let requests = await transport.requests
        XCTAssertEqual(requests.filter { $0.method == "resources/subscribe" && $0.params?.objectValue?["uri"] == .string("fixture://one") }.count, 1)
        XCTAssertFalse(requests.contains { $0.method == "resources/unsubscribe" && $0.params?.objectValue?["uri"] == .string("fixture://one") })
        existing.cancel(); held?.cancel()
    }
    func testClosedConnectionDoesNotRestartForLateSubscriptionCleanup() async throws {
        let gate = ResourceWatchGate(), transport = ResourceWatchTransport(gate: gate)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.watchResource(uri: "fixture://one", authority: .init()) }
        for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        task.cancel(); await client.close(); await gate.release()
        do { _ = try await task.value; XCTFail("Closed watch must not be returned") } catch {}
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.method == "resources/unsubscribe" })
        XCTAssertEqual(requests.filter { $0.method == "initialize" }.count, 1)
    }
    func testCancelledLegacySubscriptionCleansUpAnAcceptedLateResponse() async throws {
        let gate = ResourceWatchGate(), transport = ResourceWatchTransport(gate: gate)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.watchResource(uri: "fixture://one", authority: .init()) }
        for _ in 0..<200 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        task.cancel(); await gate.release()
        do { _ = try await task.value; XCTFail("Cancelled watch must not be returned") } catch {}
        for _ in 0..<200 {
            if await transport.requests.contains(where: { $0.method == "resources/unsubscribe" }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.filter { $0.method == "resources/subscribe" }.count, 1)
        XCTAssertEqual(requests.filter { $0.method == "resources/unsubscribe" }.count, 1)
    }
    func testLegacySubscribersShareExactURIsAndReleaseOnlyTheirOwnInterest() async throws {
        let transport = ResourceWatchTransport(), client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let firstValue = try await client.watchResource(uri: "fixture://one", authority: .init())
        let secondValue = try await client.watchResource(uri: "fixture://one", authority: .init())
        let otherValue = try await client.watchResource(uri: "fixture://two", authority: .init())
        let first = try XCTUnwrap(firstValue), second = try XCTUnwrap(secondValue), other = try XCTUnwrap(otherValue)
        var methods = await transport.requests.map(\.method)
        XCTAssertEqual(methods.filter { $0 == "resources/subscribe" }.count, 2)
        first.cancel()
        try await Task.sleep(for: .milliseconds(50))
        methods = await transport.requests.map(\.method)
        XCTAssertEqual(methods.filter { $0 == "resources/unsubscribe" }.count, 0)
        try await transport.emit(uri: "fixture://one")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(second.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        second.cancel()
        for _ in 0..<200 {
            if await transport.requests.filter({ $0.method == "resources/unsubscribe" }).count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requests = await transport.requests.filter { $0.method == "resources/unsubscribe" }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.params?.objectValue?["uri"], .string("fixture://one"))
        other.cancel()
    }

    func testUnsupportedLegacyServerDoesNotReceiveSubscription() async throws {
        let transport = ResourceWatchTransport(advertised: false)
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let watch = try await client.watchResource(uri: "fixture://one", authority: .init())
        XCTAssertNil(watch)
        let requests = await transport.requests
        XCTAssertFalse(requests.contains { $0.method == "resources/subscribe" })
        await client.close()
    }
}
