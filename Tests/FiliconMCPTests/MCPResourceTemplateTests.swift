import Foundation
import XCTest
@testable import FiliconMCP

private actor TemplateGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private actor TemplateFixture: MCPGuardedTransport {
    let modern: Bool
    let advertised: Bool
    let pages: [[String: MCPJSONValue]]
    let gate: TemplateGate?
    private(set) var requests: [MCPRPCRequest] = []
    init(modern: Bool, advertised: Bool = true, pages: [[String: MCPJSONValue]], gate: TemplateGate? = nil) {
        self.modern = modern; self.advertised = advertised; self.pages = pages; self.gate = gate
    }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority, serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        if request.method == "resources/templates/list", let gate { await gate.wait() }
        try authority.commit { requests.append(request) }
        switch request.method {
        case "initialize":
            if modern { return .init(id: request.id, error: .init(code: -32601, message: "modern")) }
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy),
                "capabilities": .object(advertised ? ["resources": .object([:])] : [:])]))
        case "server/discover": return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)]),
            "capabilities": .object(advertised ? ["resources": .object([:])] : [:])]))
        case "resources/templates/list":
            let index = request.params?.objectValue?["cursor"] == nil ? 0 : 1
            return .init(id: request.id, result: .object(pages[min(index, pages.count - 1)]))
        default: throw MCPError.unavailable("Unexpected request")
        }
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async {}
}

private struct TemplateFactory: MCPConnectionFactory {
    let fixture: TemplateFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: fixture)
    }
}

final class MCPResourceTemplateTests: XCTestCase {
    private let template: MCPJSONValue = .object(["uriTemplate": .string("fixture://docs/{name}{?format}"), "name": .string("Document"),
        "title": .string("Example"), "description": .string("A document"), "mimeType": .string("text/plain")])
    func testListsTemplatePagesInBothEras() async throws {
        for modern in [false, true] {
            let fixture = TemplateFixture(modern: modern, pages: [
                ["resourceTemplates": .array([template]), "nextCursor": .string("next")],
                ["resourceTemplates": .array([.object(["uriTemplate": .string("fixture://other/{id}"), "name": .string("Other")])])]])
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            let result = try await client.listResourceTemplates(authority: .init())
            XCTAssertEqual(result.map(\.name), ["Document", "Other"])
            XCTAssertEqual(result.first?.uriTemplate, "fixture://docs/{name}{?format}")
            let requests = await fixture.requests.filter { $0.method == "resources/templates/list" }
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests.last?.params?.objectValue?["cursor"], .string("next"))
            if modern { XCTAssertNotNil(requests.last?.params?.objectValue?["_meta"]) }
            await client.close()
        }
    }
    func testMissingCapabilityAndMalformedCatalogFail() async throws {
        let fixture = TemplateFixture(modern: false, advertised: false, pages: [["resourceTemplates": .array([])]])
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        do { _ = try await client.listResourceTemplates(authority: .init()); XCTFail("Resources unavailable") }
        catch let error as MCPError { guard case .capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") } }
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "resources/templates/list" })
        await client.close()
        let badPages: [[[String: MCPJSONValue]]] = [
            [["resourceTemplates": .array([.object(["name": .string("Missing URI")])])]],
            [["resourceTemplates": .array([template, template])]],
            [["resourceTemplates": .array([]), "nextCursor": .string("next")], ["resourceTemplates": .array([]), "nextCursor": .string("next")]]
        ]
        for pages in badPages {
            let client = MCPClient(serverIdentifier: "fixture", transport: TemplateFixture(modern: false, pages: pages))
            do { _ = try await client.listResourceTemplates(authority: .init()); XCTFail("Invalid catalog") }
            catch let error as MCPError { guard case .malformedMessage = error else { return XCTFail("Unexpected \(error)") } }
            await client.close()
        }
    }
    func testServiceHidesUnadvertisedCompletions() async throws {
        let fixture = TemplateFixture(modern: false, pages: [["resourceTemplates": .array([template])]])
        let service = MCPService(factory: TemplateFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let available = try await service.supportsArgumentCompletion(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertFalse(available)
    }

    func testRemovalBeforeTemplateListHandoffPreventsRequest() async throws {
        let gate = TemplateGate(), fixture = TemplateFixture(modern: false, pages: [["resourceTemplates": .array([template])]], gate: gate)
        let service = MCPService(factory: TemplateFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await gate.release(); await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.listResourceTemplates(server: "fixture", expectedConfigurationVersion: version, authority: .init()) }
        defer { task.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered; XCTAssertTrue(entered)
        try await service.replaceConfigs([]); await gate.release()
        do { _ = try await task.value; XCTFail("Retired list") } catch {}
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "resources/templates/list" })
    }
}
