import Foundation
import XCTest
@testable import FiliconMCP

private actor CompletionFixture: MCPGuardedTransport {
    let modern: Bool
    let advertised: Bool
    let result: MCPJSONValue
    let gate: CompletionGate?
    private(set) var requests: [MCPRPCRequest] = []
    init(modern: Bool, advertised: Bool = true, result: MCPJSONValue, gate: CompletionGate? = nil) {
        self.modern = modern; self.advertised = advertised; self.result = result; self.gate = gate
    }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        if request.method == "completion/complete", let gate { await gate.wait() }
        try authority.commit { requests.append(request) }
        switch request.method {
        case "initialize":
            if modern { return .init(id: request.id, error: .init(code: -32601, message: "modern")) }
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy),
                "capabilities": .object(advertised ? ["completions": .object([:])] : [:])]))
        case "server/discover": return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)]),
            "capabilities": .object(advertised ? ["completions": .object([:])] : [:])]))
        case "completion/complete": return .init(id: request.id, result: result)
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async {}
}

private actor CompletionGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

private struct CompletionFactory: MCPConnectionFactory {
    let fixture: CompletionFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: fixture)
    }
}

final class MCPCompletionTests: XCTestCase {
    private let output: MCPJSONValue = .object(["completion": .object(["values": .array([.string("python"), .string("pytorch")]),
        "total": .number(10), "hasMore": .bool(true)])])

    func testCompletesPromptAndResourceWithContextAcrossEras() async throws {
        for modern in [false, true] {
            let fixture = CompletionFixture(modern: modern, result: output)
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            let prompt = try await client.completeArgument(reference: .prompt("review"), name: "language", value: "py", context: ["project": "example"], authority: .init())
            XCTAssertEqual(prompt.values, ["python", "pytorch"])
            XCTAssertEqual(prompt.total, 10); XCTAssertEqual(prompt.hasMore, true)
            _ = try await client.completeArgument(reference: .resource("file:///{path}"), name: "path", value: "src", context: [:], authority: .init())
            let requests = await fixture.requests.filter { $0.method == "completion/complete" }
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests[0].params?.objectValue?["ref"], .object(["type": .string("ref/prompt"), "name": .string("review")]))
            XCTAssertEqual(requests[0].params?.objectValue?["argument"], .object(["name": .string("language"), "value": .string("py")]))
            XCTAssertEqual(requests[0].params?.objectValue?["context"], .object(["arguments": .object(["project": .string("example")])]))
            XCTAssertEqual(requests[1].params?.objectValue?["ref"], .object(["type": .string("ref/resource"), "uri": .string("file:///{path}")]))
            await client.close()
        }
    }

    func testAvailabilityReflectsNegotiatedCapability() async throws {
        for advertised in [false, true] {
            let fixture = CompletionFixture(modern: false, advertised: advertised, result: output)
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            try await client.connect()
            let available = await client.supportsArgumentCompletion()
            XCTAssertEqual(available, advertised)
            await client.close()
            let afterClose = await client.supportsArgumentCompletion()
            XCTAssertFalse(afterClose)
        }
    }

    func testUnadvertisedCompletionDoesNotSend() async throws {
        let fixture = CompletionFixture(modern: false, advertised: false, result: output)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        do { _ = try await client.completeArgument(reference: .prompt("review"), name: "code", value: "x", context: [:], authority: .init()); XCTFail("Capability absent") }
        catch let error as MCPError { guard case .capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") } }
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "completion/complete" })
        await client.close()
    }

    func testMalformedAndOversizedCompletionsAreRejected() async throws {
        let cases: [MCPJSONValue] = [
            .object(["completion": .object(["values": .array([.bool(true)])])]),
            .object(["completion": .object(["values": .array([]), "total": .number(-1)])]),
            .object(["completion": .object(["values": .array([]), "total": .number(1.5)])]),
            .object(["completion": .object(["values": .array([]), "hasMore": .string("yes")])]),
            .object(["resultType": .string("input_required"), "completion": .object(["values": .array([])])]),
            .object(["completion": .object(["values": .array(Array(repeating: .string("x"), count: 101))])])
        ]
        for value in cases {
            let client = MCPClient(serverIdentifier: "fixture", transport: CompletionFixture(modern: false, result: value))
            do { _ = try await client.completeArgument(reference: .prompt("review"), name: "code", value: "x", context: [:], authority: .init()); XCTFail("Invalid completion") }
            catch let error as MCPError { guard case .malformedMessage = error else { return XCTFail("Unexpected \(error)") } }
            await client.close()
        }
    }

    func testRevocationBeforeHandoffPreventsCompletionRequest() async throws {
        let gate = CompletionGate(), fence = MCPReplyFence()
        let fixture = CompletionFixture(modern: false, result: output, gate: gate)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        let task = Task { try await client.completeArgument(reference: .prompt("review"), name: "code", value: "private", context: [:], authority: MCPReplyAuthority().adding(fence)) }
        defer { task.cancel(); Task { await gate.release(); await client.close() } }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        fence.invalidate(); await gate.release()
        do { _ = try await task.value; XCTFail("Revoked") } catch {}
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "completion/complete" })
    }
    func testCompletionRequestsAreRateLimitedAndRecover() async throws {
        let fixture = CompletionFixture(modern: false, result: output)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        for _ in 0..<5 { _ = try await client.completeArgument(reference: .prompt("review"), name: "code", value: "x", context: [:], authority: .init()) }
        do { _ = try await client.completeArgument(reference: .prompt("review"), name: "code", value: "x", context: [:], authority: .init()); XCTFail("Rate limit expected") }
        catch let error as MCPError { XCTAssertEqual(error, .rateLimited) }
        let before = await fixture.requests.filter { $0.method == "completion/complete" }
        XCTAssertEqual(before.count, 5)
        try await Task.sleep(for: .milliseconds(1_100))
        _ = try await client.completeArgument(reference: .prompt("review"), name: "code", value: "x", context: [:], authority: .init())
        let after = await fixture.requests.filter { $0.method == "completion/complete" }
        XCTAssertEqual(after.count, 6)
        await client.close()
    }

    func testRateLimitDoesNotRetireServiceConnection() async throws {
        let fixture = CompletionFixture(modern: false, result: output)
        let service = MCPService(factory: CompletionFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        for _ in 0..<5 {
            _ = try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "code", value: "x", context: [:], expectedConfigurationVersion: version, authority: .init())
        }
        do {
            _ = try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "code", value: "x", context: [:], expectedConfigurationVersion: version, authority: .init())
            XCTFail("Rate limit expected")
        } catch let error as MCPError { XCTAssertEqual(error, .rateLimited) }
        try await Task.sleep(for: .milliseconds(1_100))
        let result = try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "code", value: "x", context: [:], expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(result.values, ["python", "pytorch"])
    }

    func testModernStdioCompletionUsesRealTransport() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='server/discover': out={'result':{'supportedVersions':['2026-07-28'],'capabilities':{'completions':{}}}}
            elif m=='completion/complete' and p.get('ref')=={'type':'ref/resource','uri':'file:///{path}'} and p.get('argument')=={'name':'path','value':'s'} and p.get('context')=={'arguments':{'project':'demo'}} and p.get('_meta',{}).get('io.modelcontextprotocol/protocolVersion')=='2026-07-28':
                out={'result':{'resultType':'complete','completion':{'values':['src','scripts'],'hasMore':False}}}
            else: out={'error':{'code':-32602,'message':'unexpected'}}
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let connection = try await DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }).connection(for: config)
        defer { Task { await connection.close() } }
        let guarded = try XCTUnwrap(connection as? any MCPGuardedCompletionConnection)
        let result = try await guarded.completeArgument(reference: .resource("file:///{path}"), name: "path", value: "s", context: ["project": "demo"], authority: .init())
        XCTAssertEqual(result.values, ["src", "scripts"])
        XCTAssertEqual(result.hasMore, false)
    }

    func testRemovingServerBeforeCompletionHandoffPreventsRequest() async throws {
        let gate = CompletionGate(), fixture = CompletionFixture(modern: false, result: output, gate: gate)
        let service = MCPService(factory: CompletionFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await gate.release(); await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "code", value: "private", context: [:], expectedConfigurationVersion: version, authority: .init()) }
        defer { task.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await task.value; XCTFail("Retired request") } catch {}
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "completion/complete" })
    }

    func testModernLoopbackHTTPCompletionThroughDefaultFactory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-completion-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appending(path: "port")
        let script = """
        import http.server,json,sys
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version='HTTP/1.1'
            def log_message(self,*args): pass
            def do_POST(self):
                req=json.loads(self.rfile.read(int(self.headers.get('Content-Length','0')))); method=req.get('method'); p=req.get('params',{})
                if self.headers.get('Mcp-Method')!=method or self.headers.get('MCP-Protocol-Version')!='2026-07-28' or p.get('_meta',{}).get('io.modelcontextprotocol/protocolVersion')!='2026-07-28':
                    out={'error':{'code':-32602,'message':'invalid metadata'}}
                elif method=='server/discover': out={'result':{'supportedVersions':['2026-07-28'],'capabilities':{'completions':{},'resources':{}}}}
                elif method=='resources/templates/list': out={'result':{'resourceTemplates':[{'uriTemplate':'fixture://docs/{name}{?format}','name':'Document'}]}}
                elif method=='resources/read' and p.get('uri')=='fixture://docs/report?format=txt' and self.headers.get('Mcp-Name')=='fixture://docs/report?format=txt':
                    out={'result':{'contents':[{'uri':p['uri'],'text':'http document'}]}}
                elif method=='completion/complete' and p.get('ref')=={'type':'ref/prompt','name':'review'} and p.get('argument')=={'name':'language','value':'py'} and p.get('context')=={'arguments':{'project':'demo'}}:
                    out={'result':{'resultType':'complete','completion':{'values':['python'],'total':1,'hasMore':False}}}
                else: out={'error':{'code':-32602,'message':'unexpected request'}}
                body=json.dumps({'jsonrpc':'2.0','id':req['id'],**out}).encode()
                self.send_response(200); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
        server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler); server.daemon_threads=True
        with open(sys.argv[1],'w') as out: out.write(str(server.server_address[1]))
        server.serve_forever()
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", script, ready.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        for _ in 0..<300 { if FileManager.default.fileExists(atPath: ready.path) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let port = try String(contentsOf: ready, encoding: .utf8)
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp"))
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: .streamableHTTP(url: endpoint, headerReferences: [:]))
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([config])
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let result = try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "language", value: "py", context: ["project": "demo"], expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(result.values, ["python"]); XCTAssertEqual(result.total, 1); XCTAssertEqual(result.hasMore, false)
        let templates = try await service.listResourceTemplates(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        let source = try XCTUnwrap(templates.first?.uriTemplate)
        let uri = try MCPURITemplate(source).expand(["name": .string("report"), "format": .string("txt")])
        let resource = try await service.readResource(server: "fixture", uri: uri, expectedConfigurationVersion: version, authority: .init()) { _ in
            XCTFail("No form expected"); return .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(resource.contents.first?.text, "http document")
    }

}
