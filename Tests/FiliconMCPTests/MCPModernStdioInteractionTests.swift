import Foundation
import XCTest
@testable import FiliconMCP

private actor ModernFormGate {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

final class MCPModernStdioInteractionTests: XCTestCase {
    func testExplicitLegacyVersionOfferUsesLegacyStdioOnlyWhenConsistent() async throws {
        for scenario in ["valid", "wrong-request", "contradictory", "malformed"] {
            let root = FileManager.default.temporaryDirectory.appending(path: "filicon-version-offer-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let marker = root.appending(path: "initialized")
            let script = """
            import json,sys
            scenario=sys.argv[1]
            for line in sys.stdin:
                r=json.loads(line); m=r.get('method')
                if m=='server/discover':
                    supported=['2025-11-25']
                    if scenario=='contradictory': supported.append('2026-07-28')
                    if scenario=='malformed': supported.append(42)
                    requested='2099-01-01' if scenario=='wrong-request' else '2026-07-28'
                    out={'error':{'code':-32022,'message':'unsupported','data':{'supported':supported,'requested':requested}}}
                elif m=='initialize':
                    open(sys.argv[2],'w').write('initialized')
                    out={'result':{'protocolVersion':'2025-11-25'}}
                elif m=='notifications/initialized': continue
                elif m=='tools/call': out={'result':{'content':[{'type':'text','text':'legacy'}]}}
                else: continue
                print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
            """
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, scenario, marker.path])
            let client = MCPClient(serverIdentifier: "fixture", transport: transport)
            if scenario == "valid" {
                try await client.connect()
                let mode = await client.mode
                XCTAssertEqual(mode, .legacy)
                XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
                let result = try await client.callTool(name: "fixture", arguments: .object([:]))
                XCTAssertEqual(result.content.first?.text, "legacy")
            } else {
                do { try await client.connect(); XCTFail("Malformed version offer must not select legacy") } catch {}
                XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
            }
            await client.close()
        }
    }

    private func connection(script: String) async throws -> any MCPInteractiveConnection {
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let connection = try await factory.connection(for: config)
        return try XCTUnwrap(connection as? any MCPInteractiveConnection)
    }

    func testDualEraFormWorksThroughDefaultServiceAndAuthorizedDispatcher() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='server/discover': out={'result':{'resultType':'complete','supportedVersions':['2026-07-28','2025-11-25']}}
            elif m=='tools/list': out={'result':{'resultType':'complete','tools':[{'name':'send','inputSchema':{'type':'object'}}]}}
            elif m=='tools/call' and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','requestState':'service-state','inputRequests':{'confirm':{'method':'elicitation/create','params':{'mode':'form','message':'Confirm delivery','requestedSchema':{'type':'object','properties':{}}}}}}}
            elif m=='tools/call' and p.get('requestState')=='service-state' and p['inputResponses']=={'confirm':{'action':'decline'}}:
                out={'result':{'resultType':'complete','content':[{'type':'text','text':'declined'}]}}
            elif m=='tools/call': out={'error':{'code':-32602,'message':'wrong response'}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let service = MCPService(factory: factory)
        try await service.replaceConfigs([MCPServerConfig(identifier: "mail", displayName: "Mail",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))])
        defer { Task { await service.disconnectAll() } }
        let catalog = await service.catalog()
        let tool = try XCTUnwrap(catalog.tools.first)
        let version = try XCTUnwrap(catalog.configurationVersions["mail"])
        let authorization = MCPAuthorizationCoordinator()
        let dispatcher = MCPAuthorizedDispatcher(service: service, authorization: authorization)
        let arguments: MCPJSONValue = .object([:])
        let target = await authorization.makeTarget(serverIdentifier: "mail", accountIdentifier: "fixture-account",
            conversationIdentifier: "fixture-conversation", toolName: "send", arguments: arguments, configurationVersion: version)
        guard case .approvalRequired(let approval) = await authorization.prepare(target: target, descriptor: tool, policy: .init()) else {
            return XCTFail("Expected tool approval")
        }
        let resolved = try await authorization.resolve(requestID: approval.id, resolution: .allowOnce, policy: .init())
        let receipt = try XCTUnwrap(resolved)
        let result = try await dispatcher.dispatch(target: target, arguments: arguments, receipt: receipt,
                                                   expectedConfigurationVersion: version) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Confirm delivery"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "declined")
    }

    func testModernStdioFormIsScopedAndResumesWithOriginalState() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            req = json.loads(line)
            method = req.get('method')
            if method == 'initialize':
                out = {'error': {'code': -32601, 'message':'modern only'}}
            elif method == 'server/discover':
                caps = req['params']['_meta']['io.modelcontextprotocol/clientCapabilities']
                if 'elicitation' not in caps: sys.exit(8)
                out = {'result': {'resultType':'complete', 'supportedVersions':['2026-07-28']}}
            elif method == 'tools/call':
                p = req['params']
                if 'inputResponses' not in p:
                    out = {'result': {'resultType':'input_required', 'requestState':'opaque-✓', 'inputRequests': {'form': {'method':'elicitation/create','params': {'mode':'form','message':'Choose','requestedSchema': {'type':'object','properties':{}}}}}}}
                elif p.get('requestState') == 'opaque-✓' and p['inputResponses'] == {'form': {'action':'decline'}} and p['arguments'] == {'x':1}:
                    out = {'result': {'resultType':'complete','content':[{'type':'text','text':'done'}]}}
                else:
                    out = {'error': {'code':-32602,'message':'invalid retry'}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':req['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let connection = try await factory.connection(for: config)
        guard let interactive = connection as? any MCPInteractiveConnection else { return XCTFail("Missing interactive connection") }
        defer { Task { await connection.close() } }
        let result = try await interactive.callTool(name: "example", arguments: .object(["x": .number(1)])) { request in
            XCTAssertEqual(request.method, "elicitation/create")
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Choose"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "done")
    }

    func testRevokedFormAuthorityPreventsRetry() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='initialize': out={'error':{'code':-32601,'message':'modern'}}
            elif m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}}
            elif m=='tools/call' and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','inputRequests':{'form':{'method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}}}}
            elif m=='tools/call': out={'result':{'resultType':'complete','content':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        let fence = MCPReplyFence()
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                fence.invalidate()
                return MCPServerReply.result(.object(["action": .string("decline")])).guarded(by: fence)
            }
            XCTFail("A revoked form response must never be sent")
        } catch {
            XCTAssertEqual(error as? MCPError, .cancelled)
        }
    }

    func testUnsupportedModernInputDoesNotPromptOrRetry() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='initialize': out={'error':{'code':-32601,'message':'modern'}}
            elif m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}}
            elif m=='tools/call': out={'result':{'resultType':'input_required','inputRequests':{'sample':{'method':'sampling/createMessage','params':{}}}}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                XCTFail("Unsupported requests must not reach the form handler")
                return .result(.object(["action": .string("decline")]))
            }
            XCTFail("Unsupported input must fail")
        } catch {
            guard case MCPError.capabilityUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testConcurrentCallsKeepTheirFormAnswersSeparate() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='initialize': out={'error':{'code':-32601,'message':'modern'}}
            elif m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}}
            elif m=='tools/call':
                owner=p['arguments']['owner']
                if 'inputResponses' not in p:
                    out={'result':{'resultType':'input_required','requestState':owner,'inputRequests':{'form':{'method':'elicitation/create','params':{'message':owner,'requestedSchema':{'type':'object','properties':{}}}}}}}
                elif p['requestState']==owner and p['inputResponses']=={'form':{'action':'accept','content':{'owner':owner}}}:
                    out={'result':{'resultType':'complete','content':[{'type':'text','text':owner}]}}
                else: out={'error':{'code':-32602,'message':'mixed answers'}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        try await client.connect()
        async let first = client.callTool(name: "example", arguments: .object(["owner": .string("one")])) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("one"))
            return .result(.object(["action": .string("accept"), "content": .object(["owner": .string("one")])]))
        }
        async let second = client.callTool(name: "example", arguments: .object(["owner": .string("two")])) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("two"))
            return .result(.object(["action": .string("accept"), "content": .object(["owner": .string("two")])]))
        }
        let (one, two) = try await (first, second)
        XCTAssertEqual(one.content.first?.text, "one")
        XCTAssertEqual(two.content.first?.text, "two")
    }

    func testCancelledFormCannotSendALateAnswer() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-modern-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        marker=sys.argv[1]
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='initialize': out={'error':{'code':-32601,'message':'modern'}}
            elif m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}}
            elif m=='tools/call' and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','inputRequests':{'form':{'method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}}}}
            elif m=='tools/call':
                open(marker,'w').write('unexpected retry')
                out={'result':{'resultType':'complete','content':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path], environmentReferences: [:], workingDirectory: nil))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let connection = try await factory.connection(for: config)
        let client = try XCTUnwrap(connection as? any MCPInteractiveConnection)
        defer { Task { await client.close() } }
        let gate = ModernFormGate()
        let task = Task {
            try await client.callTool(name: "example", arguments: .object([:])) { _ in
                await gate.wait()
                return .result(.object(["action": .string("decline")]))
            }
        }
        for _ in 0..<500 {
            if await gate.entered { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled call succeeded") } catch {}
        await gate.release()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
}
