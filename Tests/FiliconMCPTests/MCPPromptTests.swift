import Foundation
import XCTest
@testable import FiliconMCP

private actor PromptFixture: MCPInteractiveTransport, MCPGuardedTransport {
    let modern: Bool
    let withTools: Bool
    let withPrompts: Bool
    let pages: [[String: MCPJSONValue]]
    let result: MCPJSONValue
    let interactive: Bool
    let revokeAfterFirstPage: MCPReplyFence?
    private(set) var requests: [MCPRPCRequest] = []
    init(modern: Bool, withTools: Bool = true, withPrompts: Bool = true, pages: [[String: MCPJSONValue]], result: MCPJSONValue, interactive: Bool = false, revokeAfterFirstPage: MCPReplyFence? = nil) {
        self.modern = modern; self.withTools = withTools; self.withPrompts = withPrompts; self.pages = pages; self.result = result; self.interactive = interactive
        self.revokeAfterFirstPage = revokeAfterFirstPage
    }
    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        requests.append(request)
        var advertised: [String: MCPJSONValue] = [:]
        if withTools { advertised["tools"] = .object([:]) }
        if withPrompts { advertised["prompts"] = .object([:]) }
        let capabilities: MCPJSONValue = .object(advertised)
        switch request.method {
        case "initialize":
            if modern { return .init(id: request.id, error: .init(code: -32601, message: "modern")) }
            return .init(id: request.id, result: .object(["protocolVersion": .string(MCPProtocol.legacy), "capabilities": capabilities]))
        case "server/discover": return .init(id: request.id, result: .object(["supportedVersions": .array([.string(MCPProtocol.current)]), "capabilities": capabilities]))
        case "tools/list":
            guard withTools else { return .init(id: request.id, error: .init(code: -32601, message: "No tools")) }
            return .init(id: request.id, result: .object(["tools": .array([])]))
        case "prompts/list":
            let index = request.params?.objectValue?["cursor"] == nil ? 0 : 1
            if index == 0 { revokeAfterFirstPage?.invalidate() }
            return .init(id: request.id, result: .object(pages[min(index, pages.count - 1)]))
        case "prompts/get":
            if interactive && request.params?.objectValue?["requestState"] == nil {
                return .init(id: request.id, result: .object(["resultType": .string("input_required"),
                    "requestState": .string("opaque"), "inputRequests": .object(["form": .object([
                        "method": .string("elicitation/create"), "params": .object(["message": .string("Confirm"),
                            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])])])])]))
            }
            return .init(id: request.id, result: result)
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout)
    }
    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority, serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try authority.commit {}
        return try await self.request(request, timeout: timeout)
    }
    func notify(_ notification: MCPRPCNotification) async throws {}
    func close() async {}
}

private struct PromptFactory: MCPConnectionFactory {
    let fixture: PromptFixture
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        MCPClient(serverIdentifier: config.identifier, transport: fixture, supportsElicitationForm: true)
    }
}

private actor PromptGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async { entered = true; if !released { await withCheckedContinuation { continuation = $0 } } }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

final class MCPPromptTests: XCTestCase {
    private let descriptor: MCPJSONValue = .object(["name": .string("review/程式"), "title": .string("Review"), "description": .string("Inspect code"),
        "arguments": .array([.object(["name": .string("code"), "description": .string("Source"), "required": .bool(true)])])])
    private let output: MCPJSONValue = .object(["description": .string("Prompt"), "messages": .array([
        .object(["role": .string("user"), "content": .object(["type": .string("text"), "text": .string("Please inspect")])]),
        .object(["role": .string("assistant"), "content": .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string("AAEC")])]),
        .object(["role": .string("user"), "content": .object(["type": .string("resource"), "resource": .object(["uri": .string("fixture://doc"), "text": .string("source")])])])
    ])])

    func testListsPagesAndGetsPromptInBothEras() async throws {
        for modern in [false, true] {
            let fixture = PromptFixture(modern: modern, pages: [
                ["prompts": .array([descriptor]), "nextCursor": .string("next")],
                ["prompts": .array([.object(["name": .string("second")])])]
            ], result: output)
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            let prompts = try await client.listPrompts(authority: .init())
            XCTAssertEqual(prompts.map(\.name), ["review/程式", "second"])
            XCTAssertEqual(prompts[0].arguments.first?.required, true)
            let result = try await client.getPrompt(name: prompts[0].name, arguments: ["code": "let x = 1"], authority: .init()) { _ in
                XCTFail("No form expected"); return .result(.object(["action": .string("cancel")]))
            }
            XCTAssertEqual(result.messages.map(\.role), ["user", "assistant", "user"])
            XCTAssertEqual(result.messages[1].content.objectValue?["data"], .string("AAEC"))
            let requests = await fixture.requests
            let get = try XCTUnwrap(requests.first { $0.method == "prompts/get" })
            XCTAssertEqual(get.params?.objectValue?["name"], .string("review/程式"))
            XCTAssertEqual(get.params?.objectValue?["arguments"], .object(["code": .string("let x = 1")]))
            await client.close()
        }
    }

    func testPromptOnlyServerDoesNotRequireToolsCapability() async throws {
        let fixture = PromptFixture(modern: false, withTools: false, pages: [["prompts": .array([descriptor])]], result: output)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        let tools = try await client.listTools()
        XCTAssertTrue(tools.isEmpty)
        let prompts = try await client.listPrompts(authority: .init())
        XCTAssertEqual(prompts.count, 1)
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method == "tools/list" })
        await client.close()
    }

    func testModernPromptFormRetriesWithOriginalArgumentsAndNewID() async throws {
        let fixture = PromptFixture(modern: true, pages: [["prompts": .array([descriptor])]], result: output, interactive: true)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture, supportsElicitationForm: true)
        _ = try await client.getPrompt(name: "review/程式", arguments: ["code": "example"], authority: .init()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        let requests = await fixture.requests.filter { $0.method == "prompts/get" }
        XCTAssertEqual(requests.count, 2)
        guard requests.count == 2 else { return }
        XCTAssertNotEqual(requests[0].id, requests[1].id)
        XCTAssertEqual(requests[1].params?.objectValue?["name"], .string("review/程式"))
        XCTAssertEqual(requests[1].params?.objectValue?["arguments"], .object(["code": .string("example")]))
        XCTAssertEqual(requests[1].params?.objectValue?["requestState"], .string("opaque"))
        XCTAssertEqual(requests[1].params?.objectValue?["inputResponses"], .object(["form": .object(["action": .string("decline")])]))
        await client.close()
    }

    func testMalformedPromptMessagesFailInsteadOfDroppingContent() async throws {
        let values: [MCPJSONValue] = [
            .object(["role": .string("system"), "content": .object(["type": .string("text"), "text": .string("x")])]),
            .object(["role": .string("user"), "content": .object(["type": .string("image"), "data": .string("bad!"), "mimeType": .string("image/png")])]),
            .object(["role": .string("user"), "content": .object(["type": .string("resource"), "resource": .object(["uri": .string("fixture://x"), "text": .string("x"), "blob": .string("eA==")])])]),
            .object(["role": .string("user"), "content": .object(["type": .string("unknown")])])
        ]
        for value in values {
            let fixture = PromptFixture(modern: false, pages: [["prompts": .array([])]], result: .object(["messages": .array([value])]))
            let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
            do { _ = try await client.getPrompt(name: "x", arguments: [:], authority: .init()) { _ in .result(.object(["action": .string("cancel")])) }; XCTFail("Invalid message") }
            catch let error as MCPError { guard case .malformedMessage = error else { return XCTFail("Unexpected \(error)") } }
            await client.close()
        }
    }
    func testRevocationBetweenPagesPreventsAnotherRequest() async throws {
        let fence = MCPReplyFence()
        let fixture = PromptFixture(modern: true, pages: [["prompts": .array([descriptor]), "nextCursor": .string("next")]],
                                    result: output, revokeAfterFirstPage: fence)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        do { _ = try await client.listPrompts(authority: MCPReplyAuthority().adding(fence)); XCTFail("Revoked list must fail") }
        catch let error as MCPError { XCTAssertEqual(error, .cancelled) }
        let requests = await fixture.requests.filter { $0.method == "prompts/list" }
        XCTAssertEqual(requests.count, 1)
        await client.close()
    }

    func testUndeclaredPromptCapabilityDoesNotSendPromptRequests() async throws {
        let fixture = PromptFixture(modern: false, withPrompts: false, pages: [["prompts": .array([])]], result: output)
        let client = MCPClient(serverIdentifier: "fixture", transport: fixture)
        do { _ = try await client.listPrompts(authority: .init()); XCTFail("Capability is absent") }
        catch let error as MCPError { guard case .capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") } }
        do { _ = try await client.getPrompt(name: "review", arguments: [:], authority: .init()) { _ in .result(.object(["action": .string("cancel")])) }; XCTFail("Capability is absent") }
        catch let error as MCPError { guard case .capabilityUnavailable = error else { return XCTFail("Unexpected \(error)") } }
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.method.hasPrefix("prompts/") })
        await client.close()
    }

    func testPromptListRejectsRepeatedCursorAndDuplicateNames() async throws {
        let badPages: [[[String: MCPJSONValue]]] = [
            [["prompts": .array([]), "nextCursor": .string("next")], ["prompts": .array([]), "nextCursor": .string("next")]],
            [["prompts": .array([descriptor, descriptor])]]
        ]
        for pages in badPages {
            let client = MCPClient(serverIdentifier: "fixture", transport: PromptFixture(modern: false, pages: pages, result: output))
            do { _ = try await client.listPrompts(authority: .init()); XCTFail("Invalid catalog") }
            catch let error as MCPError { guard case .malformedMessage = error else { return XCTFail("Unexpected \(error)") } }
            await client.close()
        }
    }

    func testServiceRemovalDuringPromptFormPreventsRetry() async throws {
        let fixture = PromptFixture(modern: true, pages: [["prompts": .array([descriptor])]], result: output, interactive: true)
        let service = MCPService(factory: PromptFactory(fixture: fixture)), gate = PromptGate()
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await gate.release(); await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let task = Task { try await service.getPrompt(server: "fixture", name: "review/程式", arguments: ["code": "example"],
            expectedConfigurationVersion: version, authority: .init()) { _ in
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            } }
        defer { task.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        try await service.replaceConfigs([])
        await gate.release()
        do { _ = try await task.value; XCTFail("Retired prompt must fail") } catch {}
        let requests = await fixture.requests.filter { $0.method == "prompts/get" }
        XCTAssertEqual(requests.count, 1)
    }

    func testServiceRejectsStaleOrRevokedPromptList() async throws {
        let fixture = PromptFixture(modern: false, withTools: false, pages: [["prompts": .array([descriptor])]], result: output)
        let service = MCPService(factory: PromptFactory(fixture: fixture))
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .streamableHTTP(url: URL(string: "https://fixture.example/mcp")!, headerReferences: [:]))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let revoked = MCPReplyFence(); revoked.invalidate()
        do { _ = try await service.listPrompts(server: "fixture", expectedConfigurationVersion: version, authority: MCPReplyAuthority().adding(revoked)); XCTFail("Revoked") } catch {}
        do { _ = try await service.listPrompts(server: "fixture", expectedConfigurationVersion: version + 1, authority: .init()); XCTFail("Stale") } catch {}
        let before = await fixture.requests.filter { $0.method == "prompts/list" }
        XCTAssertTrue(before.isEmpty)
        let prompts = try await service.listPrompts(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(prompts.first?.name, "review/程式")
    }

    func testModernStdioPromptFormUsesRealTransport() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='server/discover': out={'result':{'supportedVersions':['2026-07-28'],'capabilities':{'prompts':{}}}}
            elif m=='prompts/get' and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','requestState':'opaque','inputRequests':{'form':{'method':'elicitation/create','params':{'message':'Choose','requestedSchema':{'type':'object','properties':{}}}}}}}
            elif m=='prompts/get' and p.get('name')=='review' and p.get('arguments')=={'code':'example'} and p.get('requestState')=='opaque' and p.get('inputResponses')=={'form':{'action':'decline'}}:
                out={'result':{'resultType':'complete','messages':[{'role':'user','content':{'type':'text','text':'done'}}]}}
            else: out={'error':{'code':-32602,'message':'unexpected'}}
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let connection = try await DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }).connection(for: config)
        defer { Task { await connection.close() } }
        let prompts = try XCTUnwrap(connection as? any MCPGuardedPromptConnection)
        let result = try await prompts.getPrompt(name: "review", arguments: ["code": "example"], authority: .init()) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.messages.first?.content.objectValue?["text"], .string("done"))
    }

    func testPromptOnlyLegacySSEThroughDefaultFactory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-prompt-sse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appending(path: "port")
        let script = """
        import http.server,json,queue,sys
        events=queue.Queue()
        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version='HTTP/1.1'
            def log_message(self,*args): pass
            def do_GET(self):
                self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.end_headers()
                self.wfile.write(b'event: endpoint\\ndata: /messages?session=prompt\\n\\n'); self.wfile.flush()
                try:
                    while True:
                        v=events.get(); self.wfile.write(b'event: message\\ndata: '+json.dumps(v).encode()+b'\\n\\n'); self.wfile.flush()
                except (BrokenPipeError,ConnectionResetError): pass
            def do_POST(self):
                body=self.rfile.read(int(self.headers.get('Content-Length','0')))
                if self.path=='/sse': self.send_response(405); self.send_header('Content-Length','0'); self.end_headers(); return
                if self.path!='/messages?session=prompt': self.send_response(404); self.send_header('Content-Length','0'); self.end_headers(); return
                req=json.loads(body); method=req.get('method')
                self.send_response(202); self.send_header('Content-Length','0'); self.end_headers()
                if 'id' not in req: return
                if method=='initialize': result={'protocolVersion':'2024-11-05', 'capabilities':{'prompts':{},'completions':{},'resources':{}}}
                elif method=='prompts/list': result={'prompts':[{'name':'review','arguments':[{'name':'code','required':True}]}]}
                elif method=='resources/templates/list': result={'resourceTemplates':[{'uriTemplate':'fixture://docs/{name}{?format}','name':'Document'}]}
                elif method=='resources/read' and req['params'].get('uri')=='fixture://docs/report?format=txt':
                    result={'contents':[{'uri':'fixture://docs/report?format=txt','text':'document'}]}
                elif method=='completion/complete' and req['params'].get('ref')=={'type':'ref/prompt','name':'review'} and req['params'].get('argument')=={'name':'code','value':'exa'}:
                    result={'completion':{'values':['example'],'hasMore':False}}
                elif method=='prompts/get' and req['params'].get('name')=='review' and req['params'].get('arguments')=={'code':'example'}:
                    result={'messages':[{'role':'user','content':{'type':'text','text':'Review example'}}]}
                else:
                    events.put({'jsonrpc':'2.0','id':req['id'],'error':{'code':-32601,'message':'unexpected'}}); return
                events.put({'jsonrpc':'2.0','id':req['id'],'result':result})
        server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler); server.daemon_threads=True
        with open(sys.argv[1],'w') as out: out.write(str(server.server_address[1]))
        server.serve_forever()
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", script, ready.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        // Foundation's synchronous wait can stall after the loopback child has
        // already exited. Termination is sufficient for this disposable server.
        defer { if process.isRunning { process.terminate() } }
        for _ in 0..<300 { if FileManager.default.fileExists(atPath: ready.path) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let port = try String(contentsOf: ready, encoding: .utf8)
        let endpoint = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/sse"))
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture", transport: .legacySSE(url: endpoint, headerReferences: [:]))
        let service = MCPService(factory: DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }))
        defer { Task { await service.disconnectAll() } }
        try await service.replaceConfigs([config])
        let catalog = await service.catalog(), version = try XCTUnwrap(catalog.configurationVersions["fixture"])
        let completionAvailable = try await service.supportsArgumentCompletion(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertTrue(completionAvailable)
        let prompts = try await service.listPrompts(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(prompts.first?.name, "review")
        let suggestions = try await service.completeArgument(server: "fixture", reference: .prompt("review"), name: "code", value: "exa", context: [:], expectedConfigurationVersion: version, authority: .init())
        XCTAssertEqual(suggestions.values, ["example"])
        let result = try await service.getPrompt(server: "fixture", name: "review", arguments: ["code": "example"],
            expectedConfigurationVersion: version, authority: .init()) { _ in XCTFail("No form expected"); return .result(.object(["action": .string("cancel")])) }
        XCTAssertEqual(result.messages.first?.content.objectValue?["text"], .string("Review example"))
        let templates = try await service.listResourceTemplates(server: "fixture", expectedConfigurationVersion: version, authority: .init())
        let template = try XCTUnwrap(templates.first)
        let uri = try MCPURITemplate(template.uriTemplate).expand(["name": .string("report"), "format": .string("txt")])
        let resource = try await service.readResource(server: "fixture", uri: uri, expectedConfigurationVersion: version, authority: .init()) { _ in
            XCTFail("No form expected"); return .result(.object(["action": .string("cancel")]))
        }
        XCTAssertEqual(resource.contents.first?.text, "document")
    }

}
