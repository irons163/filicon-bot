import Foundation
import XCTest
@testable import FiliconMCP

private actor ResourceFixture: MCPInteractiveTransport, MCPGuardedTransport {
    enum Interaction { case none, state, form, empty }
    let modern: Bool
    let contents: [MCPJSONValue]
    let interaction: Interaction
    let revokeAfterFirstList: MCPReplyFence?
    private(set) var reads: [MCPRPCRequest] = []
    private(set) var resourceLists = 0
    init(modern: Bool, contents: [MCPJSONValue], interaction: Interaction = .none, revokeAfterFirstList: MCPReplyFence? = nil) {
        self.modern = modern; self.contents = contents; self.interaction = interaction; self.revokeAfterFirstList = revokeAfterFirstList
    }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        switch request.method {
        case "initialize":
            if modern { return .init(id: request.id, error: .init(code: -32601, message: "modern")) }
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy)]))
        case "server/discover":
            return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)])]))
        case "tools/list":
            return .init(id: request.id, result: .object(["tools": .array([])]))
        case "resources/list":
            resourceLists += 1
            var page: [String: MCPJSONValue] = ["resources": .array([
                .object(["uri": .string("fixture://x"), "name": .string("Example")])
            ])]
            if resourceLists == 1, let revokeAfterFirstList {
                page["nextCursor"] = .string("next")
                revokeAfterFirstList.invalidate()
            }
            return .init(id: request.id, result: .object(page))
        case "resources/read":
            reads.append(request)
            if interaction != .none, request.params?.objectValue?["requestState"] == nil {
                var result: [String: MCPJSONValue] = ["resultType": .string("input_required"), "requestState": .string("opaque-resource-state")]
                if interaction == .form {
                    result["inputRequests"] = .object(["form": .object(["method": .string("elicitation/create"),
                        "params": .object(["message": .string("Read this resource?"), "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])])])])
                }
                if interaction == .empty { result["inputRequests"] = .object([:]) }
                return .init(id: request.id, result: .object(result))
            }
            return .init(id: request.id, result: .object(["contents": .array(contents)]))
        default: throw MCPError.unavailable("Unexpected fixture method")
        }
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit {}
        return try await self.request(request, timeout: timeout)
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async {}
}

private struct ResourceFactory: MCPConnectionFactory {
    let fixture: ResourceFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: fixture, supportsElicitationForm: true)
    }
}

private actor ListSnapshotRacingConnection: MCPConnection, MCPConnectionContentChangeObserving, MCPConnectionListMonitoringStatus {
    let feed = MCPContentChangeFeed()
    let revoke: MCPReplyFence?
    private(set) var probes = 0
    init(revoke: MCPReplyFence? = nil) { self.revoke = revoke }
    func connect() async throws {}
    func listTools() async throws -> [MCPToolDescriptor] { [] }
    func callTool(name: String, arguments: MCPJSONValue) async throws -> MCPToolResult { .init(content: []) }
    func listResources() async throws -> [MCPResourceDescriptor] { [] }
    func readResource(uri: String) async throws -> MCPResourceResult { .init(contents: []) }
    func close() async {}
    func contentListFence(_ kind: MCPContentListKind) async -> MCPReplyFence { feed.fence(for: kind) }
    func listMonitoringAvailable(_ kind: MCPContentListKind) async -> Bool? {
        probes += 1
        if probes == 1 { feed.changed(kind); revoke?.invalidate(); return false }
        return true
    }
}

private struct ListSnapshotRacingFactory: MCPConnectionFactory {
    let connection: ListSnapshotRacingConnection
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection { connection }
}

private actor ResourceFormGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

final class MCPResourceReadTests: XCTestCase {
    func testListLeaseRetriesStreamBoundaryWithoutRevivingCancelledAuthority() async throws {
        for cancelled in [false, true] {
            let fence = MCPReplyFence(), connection = ListSnapshotRacingConnection(revoke: cancelled ? fence : nil)
            let service = MCPService(factory: ListSnapshotRacingFactory(connection: connection))
            try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
                transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
            let snapshot = await service.catalog()
            let version = try XCTUnwrap(snapshot.configurationVersions["fixture"])
            if cancelled {
                do {
                    _ = try await service.browserContentLease(server: "fixture", expectedConfigurationVersion: version,
                        kind: .resources, authority: MCPReplyAuthority().adding(fence))
                    XCTFail("Revoked authority must not be retried")
                } catch {}
                let count = await connection.probes
                XCTAssertEqual(count, 1)
            } else {
                let lease = try await service.browserContentLease(server: "fixture", expectedConfigurationVersion: version,
                    kind: .resources, authority: .init())
                XCTAssertEqual(lease.listMonitoringAvailable, true)
                XCTAssertNoThrow(try lease.authority.commit {})
                let count = await connection.probes
                XCTAssertEqual(count, 2)
            }
            await service.disconnectAll()
        }
    }
    func testStandardTextAndBlobResourcesAreReadableInBothProtocolVersions() async throws {
        for modern in [false, true] {
            let fixture = ResourceFixture(modern: modern, contents: [
                .object(["uri": .string("fixture://one"), "mimeType": .string("text/plain"), "text": .string("hello 世界")]),
                .object(["uri": .string("fixture://two"), "mimeType": .string("application/octet-stream"), "blob": .string("AAEC/w==")])
            ])
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            let result = try await client.readResource(uri: "fixture://directory")
            XCTAssertEqual(result.contents, [
                .init(type: "text", text: "hello 世界", mimeType: "text/plain", uri: "fixture://one"),
                .init(type: "blob", data: "AAEC/w==", mimeType: "application/octet-stream", uri: "fixture://two")
            ])
            await client.close()
        }
    }

    func testMalformedResourceContentsAreRejected() async throws {
        let cases: [MCPJSONValue] = [
            .object(["text": .string("missing URI")]),
            .object(["uri": .string("fixture://x")]),
            .object(["uri": .string("fixture://x"), "text": .string("x"), "blob": .string("eA==")]),
            .object(["uri": .string("fixture://x"), "blob": .string("not base64!")]),
            .object(["uri": .string("fixture://x"), "text": .bool(true)])
        ]
        for item in cases {
            let client = MCPClient(serverIdentifier: "fixture", transport: ResourceFixture(modern: false, contents: [item]))
            do { _ = try await client.readResource(uri: "fixture://x"); XCTFail("Expected malformed resource") }
            catch let error as MCPError { guard case .malformedMessage = error else { return XCTFail("Unexpected \(error)") } }
            await client.close()
        }
    }

    func testModernResourceReadRetriesOpaqueStateWithNewIDAndOriginalURI() async throws {
        let fixture = ResourceFixture(modern: true, contents: [.object(["uri": .string("fixture://x"), "text": .string("done")])], interaction: .state)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        let result = try await client.readResource(uri: "fixture://x")
        XCTAssertEqual(result.contents.first?.text, "done")
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertNotEqual(reads[0].id, reads[1].id)
        XCTAssertEqual(reads[1].params?.objectValue?["uri"], .string("fixture://x"))
        XCTAssertEqual(reads[1].params?.objectValue?["requestState"], .string("opaque-resource-state"))
        await client.close()
    }

    func testEmptyInputRequestMapDoesNotRequireAFormHandler() async throws {
        let fixture = ResourceFixture(modern: true, contents: [.object(["uri": .string("fixture://x"), "text": .string("done")])], interaction: .empty)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        let result = try await client.readResource(uri: "fixture://x")
        XCTAssertEqual(result.contents.first?.text, "done")
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(reads[1].params?.objectValue?["inputResponses"], .object([:]))
        XCTAssertEqual(reads[1].params?.objectValue?["requestState"], .string("opaque-resource-state"))
        await client.close()
    }

    func testInteractiveResourceReadSendsAnswerOnlyOnOriginalRequest() async throws {
        let fixture = ResourceFixture(modern: true, contents: [.object(["uri": .string("fixture://x"), "text": .string("done")])], interaction: .form)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true)
        let result = try await client.readResource(uri: "fixture://x", authority: .init()) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Read this resource?"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.contents.first?.text, "done")
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertNotEqual(reads[0].id, reads[1].id)
        XCTAssertEqual(reads[1].params?.objectValue?["uri"], .string("fixture://x"))
        XCTAssertEqual(reads[1].params?.objectValue?["requestState"], .string("opaque-resource-state"))
        XCTAssertEqual(reads[1].params?.objectValue?["inputResponses"], .object(["form": .object(["action": .string("decline")])]))
        await client.close()
    }

    func testRevokedResourceAnswerCannotBeRetried() async throws {
        let fixture = ResourceFixture(modern: true, contents: [], interaction: .form)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true)
        let fence = MCPReplyFence()
        do {
            _ = try await client.readResource(uri: "fixture://x", authority: .init()) { _ in
                fence.invalidate()
                return MCPServerReply.result(.object(["action": .string("decline")])).guarded(by: fence)
            }
            XCTFail("Revoked answer must not be sent")
        } catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 1)
        await client.close()
    }

    func testUnscopedResourceReadDoesNotInventFormAnswer() async throws {
        let fixture = ResourceFixture(modern: true, contents: [], interaction: .form)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true)
        do { _ = try await client.readResource(uri: "fixture://x"); XCTFail("Interactive input is required") }
        catch let error as MCPError { guard case .capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") } }
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 1)
        await client.close()
    }

    func testServiceRemovalWhileResourceFormIsOpenPreventsRetry() async throws {
        let fixture = ResourceFixture(modern: true, contents: [], interaction: .form), gate = ResourceFormGate()
        let service = MCPService(factory: ResourceFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await gate.release(); await service.disconnectAll() } }
        let catalog = await service.catalog()
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.readResource(server: "fixture", uri: "fixture://x",
            expectedConfigurationVersion: version, authority: .init()) { _ in
                await gate.wait()
                return .result(.object(["action": .string("accept"), "content": .object([:])]))
            } }
        defer { task.cancel() }
        for _ in 0..<300 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await task.value; XCTFail("Retired resource read must fail") } catch {}
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 1)
    }

    func testServiceInteractiveReadRetainsOriginalAuthorityAndResource() async throws {
        let fixture = ResourceFixture(modern: true, contents: [.object(["uri": .string("fixture://x"), "text": .string("done")])], interaction: .form)
        let service = MCPService(factory: ResourceFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog()
        let version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let result = try await service.readResource(server: "fixture", uri: "fixture://x", expectedConfigurationVersion: version, authority: .init()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.contents.first?.text, "done")
        let reads = await fixture.reads
        XCTAssertEqual(reads.count, 2)
        XCTAssertEqual(reads[1].params?.objectValue?["uri"], .string("fixture://x"))
        XCTAssertEqual(reads[1].params?.objectValue?["inputResponses"], .object(["form": .object(["action": .string("decline")])]))
    }

    func testGuardedServiceListRejectsRevokedAuthorityAndStaleCatalog() async throws {
        let fixture = ResourceFixture(modern: true, contents: [])
        let service = MCPService(factory: ResourceFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let revoked = MCPReplyFence(); revoked.invalidate()
        do {
            _ = try await service.listResources(server: "fixture", expectedConfigurationVersion: version, authority: MCPReplyAuthority().adding(revoked))
            XCTFail("Revoked list must not start")
        } catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        do {
            _ = try await service.listResources(server: "fixture", expectedConfigurationVersion: version + 1, authority: .init())
            XCTFail("Stale list must not start")
        } catch {}
        let before = await fixture.resourceLists
        XCTAssertEqual(before, 0)
        let resources = try await service.listResources(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(resources.first?.uri, "fixture://x")
        let after = await fixture.resourceLists
        XCTAssertEqual(after, 1)
    }

    func testRevocationAfterFirstResourcePagePreventsAnotherPage() async throws {
        let fence = MCPReplyFence()
        let fixture = ResourceFixture(modern: true, contents: [], revokeAfterFirstList: fence)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        try await client.connect()
        do {
            _ = try await client.listResources(authority: MCPReplyAuthority().adding(fence))
            XCTFail("Revoked listing must fail")
        } catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let count = await fixture.resourceLists
        XCTAssertEqual(count, 1)
        await client.close()
    }

    func testModernStdioResourceFormUsesRealTransport() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='server/discover': out={'result':{'supportedVersions':['2026-07-28'],'capabilities':{'resources':{}}}}
            elif m=='resources/templates/list': out={'result':{'resourceTemplates':[{'uriTemplate':'fixture://{id}','name':'Fixture'}]}}
            elif m=='resources/read' and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','requestState':'opaque','inputRequests':{'form':{'method':'elicitation/create','params':{'message':'Choose','requestedSchema':{'type':'object','properties':{}}}}}}}
            elif m=='resources/read' and p.get('uri')=='fixture://x' and p.get('requestState')=='opaque' and p.get('inputResponses')=={'form':{'action':'decline'}}:
                out={'result':{'resultType':'complete','contents':[{'uri':'fixture://x','text':'done'}]}}
            else: out={'error':{'code':-32602,'message':'unexpected'}}
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let connection = try await factory.connection(for: config)
        defer { Task { await connection.close() } }
        let templates = try XCTUnwrap(connection as? any MCPGuardedResourceTemplateConnection)
        let listing = try await templates.listResourceTemplates(authority: .init())
        let source = try XCTUnwrap(listing.first?.uriTemplate)
        let uri = try MCPURITemplate(source).expand(["id": .string("x")])
        let interactive = try XCTUnwrap(connection as? any MCPInteractiveResourceConnection)
        let result = try await interactive.readResource(uri: uri, authority: .init()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.contents.first?.text, "done")
    }

    func testLargeResourceIsNotSilentlyTruncatedAndTooManyContentsFail() async throws {
        let text = String(repeating: "x", count: 1_000_001)
        let fixture = ResourceFixture(modern: false, contents: [.object(["uri": .string("fixture://x"), "text": .string(text)])])
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        let result = try await client.readResource(uri: "fixture://x")
        XCTAssertEqual(result.contents.first?.text, text)
        await client.close()
        let item: MCPJSONValue = .object(["uri": .string("fixture://x"), "text": .string("")])
        let many = MCPClient(serverIdentifier: "fixture", transport: ResourceFixture(modern: false, contents: Array(repeating: item, count: 1_001)))
        do { _ = try await many.readResource(uri: "fixture://x"); XCTFail("Expected output limit") }
        catch let error as MCPError { XCTAssertEqual(error, .outputLimitExceeded) }
        await many.close()
    }
}
