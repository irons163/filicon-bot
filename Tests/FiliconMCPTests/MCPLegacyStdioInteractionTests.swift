import Foundation
import XCTest
@testable import FiliconMCP

private actor LegacyFormGate {
    private(set) var entered = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

final class MCPLegacyStdioInteractionTests: XCTestCase {
    private func connection(script: String) async throws -> any MCPInteractiveConnection {
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let factory = DefaultMCPConnectionFactory(secretResolver: { _ in "unused" })
        let connection = try await factory.connection(for: config)
        return try XCTUnwrap(connection as? any MCPInteractiveConnection)
    }

    func testLegacyServerCanAskAndReceiveFormAnswer() async throws {
        let script = """
        import json,sys
        enabled=False
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize':
                enabled='form' in r['params'].get('capabilities',{}).get('elicitation',{})
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                if not enabled: out={'error':{'code':-32601,'message':'form capability not advertised'}}
                else:
                    original=r['id']
                    print(json.dumps({'jsonrpc':'2.0','id':'form-1','method':'elicitation/create','params':{'mode':'form','message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                    answer=json.loads(sys.stdin.readline())
                    result='declined' if answer.get('id')=='form-1' and answer.get('result')=={'action':'decline'} else 'wrong'
                    print(json.dumps({'jsonrpc':'2.0','id':original,'result':{'content':[{'type':'text','text':result}]}}),flush=True)
                    continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        let result = try await client.callTool(name: "example", arguments: .object([:])) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("Confirm"))
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "declined")
    }

    func testConcurrentCallsDoNotMixUnscopedForms() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                owner=r['params']['arguments']['owner']; original=r['id']
                print(json.dumps({'jsonrpc':'2.0','id':'form-'+owner,'method':'elicitation/create','params':{'message':owner,'requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                answer=json.loads(sys.stdin.readline())
                if answer.get('method')=='tools/call':
                    print(json.dumps({'jsonrpc':'2.0','id':answer['id'],'error':{'code':-32600,'message':'concurrent call'}}),flush=True)
                    out={'error':{'code':-32600,'message':'concurrent call'}}
                else:
                    value=answer.get('result',{}).get('content',{}).get('owner')
                    out={'result':{'content':[{'type':'text','text':value or 'wrong'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), gate = LegacyFormGate(), second = LegacyFormGate()
        defer { Task { await gate.release(); await second.release(); await client.close() } }
        try await client.connect()
        let firstCall = Task { try await client.callTool(name: "example", arguments: .object(["owner": .string("one")])) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("one"))
            await gate.wait()
            return .result(.object(["action": .string("accept"), "content": .object(["owner": .string("one")])]))
        } }
        defer { firstCall.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let firstEntered = await gate.entered
        XCTAssertTrue(firstEntered)
        if !firstEntered { await gate.release(); return }
        let secondCall = Task { try await client.callTool(name: "example", arguments: .object(["owner": .string("two")])) { request in
            XCTAssertEqual(request.params?.objectValue?["message"], .string("two"))
            await second.wait()
            return .result(.object(["action": .string("accept"), "content": .object(["owner": .string("two")])]))
        } }
        defer { secondCall.cancel() }
        try await Task.sleep(for: .milliseconds(150))
        let secondEntered = await second.entered
        XCTAssertFalse(secondEntered)
        await gate.release(); await second.release()
        let firstResult = try await firstCall.value, secondResult = try await secondCall.value
        XCTAssertEqual(firstResult.content.first?.text, "one")
        XCTAssertEqual(secondResult.content.first?.text, "two")
    }

    func testServerCancellationPreventsLateFormReply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-legacy-form-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("reply")
        let script = """
        import json,sys,time
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':42,'method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                time.sleep(0.4)
                print(json.dumps({'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':42}}),flush=True)
                out={'result':{'content':[{'type':'text','text':'done'}]}}
            elif r.get('id')==42 and 'result' in r:
                open('\(marker.path)','w').write('late reply')
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), gate = LegacyFormGate()
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.callTool(name: "example", arguments: .object([:])) { _ in
            await gate.wait()
            return .result(.object(["action": .string("accept"), "content": .object([:])]))
        } }
        defer { task.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        if !entered { await gate.release(); return }
        let result = try await task.value
        XCTAssertEqual(result.content.first?.text, "done")
        await gate.release()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testRevokedReplyAuthorityNeverSendsFormAnswer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-legacy-revoked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("reply")
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':'ask','method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                line=sys.stdin.readline()
                if line: open('\(marker.path)','w').write(line)
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), fence = MCPReplyFence()
        defer { Task { await client.close() } }
        do {
            _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                fence.invalidate()
                return MCPServerReply.result(.object(["action": .string("decline")])).guarded(by: fence)
            }
            XCTFail("A revoked answer must not be sent")
        } catch {
            // The original tool call was received without a final response.
            // Revocation prevents the form reply, not earlier remote effects.
            XCTAssertEqual(error as? MCPError, .remoteTaskOutcomeUnknown)
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTwoFormsForOneCallKeepTheirIDsAndAnswers() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                for i in (0,1):
                    print(json.dumps({'jsonrpc':'2.0','id':i,'method':'elicitation/create','params':{'message':str(i),'requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                answers=[json.loads(sys.stdin.readline()) for _ in range(2)]
                ok=all(a.get('result',{}).get('content',{}).get('answer')==str(a.get('id')) for a in answers) and {a.get('id') for a in answers}=={0,1}
                out={'result':{'content':[{'type':'text','text':'matched' if ok else 'wrong'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        let result = try await client.callTool(name: "example", arguments: .object([:])) { request in
            let value = request.params?.objectValue?["message"]?.stringValue ?? "missing"
            return .result(.object(["action": .string("accept"), "content": .object(["answer": .string(value)])]))
        }
        XCTAssertEqual(result.content.first?.text, "matched")
    }

    func testUnsupportedServerRequestReturnsAnErrorWithoutPrompting() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':0,'method':'ping'}),flush=True)
                ping=json.loads(sys.stdin.readline())
                print(json.dumps({'jsonrpc':'2.0','id':'unsupported','method':'sampling/createMessage','params':{}}),flush=True)
                answer=json.loads(sys.stdin.readline())
                ok=ping.get('id')==0 and ping.get('result')=={} and answer.get('id')=='unsupported' and answer.get('error',{}).get('code')==-32601
                out={'result':{'content':[{'type':'text','text':'rejected' if ok else 'wrong'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script)
        defer { Task { await client.close() } }
        let result = try await client.callTool(name: "example", arguments: .object([:])) { _ in
            XCTFail("Unsupported requests must not reach the form handler")
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "rejected")
    }

    func testCancellingAQueuedCallDoesNotInterruptAnotherForm() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-legacy-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appendingPathComponent("queued")
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                name=r['params']['name']
                if name=='queued': open('\(marker.path)','w').write('started')
                print(json.dumps({'jsonrpc':'2.0','id':'form-'+name,'method':'elicitation/create','params':{'message':name,'requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                answer=json.loads(sys.stdin.readline())
                out={'result':{'content':[{'type':'text','text':name if answer.get('id')=='form-'+name else 'wrong'}]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), gate = LegacyFormGate()
        defer { Task { await gate.release(); await client.close() } }
        try await client.connect()
        let first = Task { try await client.callTool(name: "first", arguments: .object([:])) { _ in
            await gate.wait(); return .result(.object(["action": .string("decline")]))
        } }
        defer { first.cancel() }
        for _ in 0..<300 { if await gate.entered { break }; try await Task.sleep(for: .milliseconds(10)) }
        let entered = await gate.entered
        XCTAssertTrue(entered)
        if !entered { await gate.release(); return }
        let queued = Task { try await client.callTool(name: "queued", arguments: .object([:])) { _ in
            XCTFail("A cancelled queued call must not prompt")
            return .result(.object(["action": .string("decline")]))
        } }
        try await Task.sleep(for: .milliseconds(100))
        queued.cancel()
        do { _ = try await queued.value; XCTFail("Expected queued call cancellation") } catch {}
        await gate.release()
        let firstResult = try await first.value
        XCTAssertEqual(firstResult.content.first?.text, "first")
        let thirdResult = try await client.callTool(name: "third", arguments: .object([:])) { _ in
            .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(thirdResult.content.first?.text, "third")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCompletedCallDoesNotPresentAFormFromTheSameRead() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                form={'jsonrpc':'2.0','id':'obsolete','method':'elicitation/create','params':{'message':'obsolete','requestedSchema':{'type':'object','properties':{}}}}
                result={'jsonrpc':'2.0','id':r['id'],'result':{'content':[{'type':'text','text':'done'}]}}
                sys.stdout.write(json.dumps(form)+'\\n'+json.dumps(result)+'\\n'); sys.stdout.flush()
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), gate = LegacyFormGate()
        defer { Task { await gate.release(); await client.close() } }
        let result = try await client.callTool(name: "example", arguments: .object([:])) { _ in
            await gate.wait()
            return .result(.object(["action": .string("decline")]))
        }
        XCTAssertEqual(result.content.first?.text, "done")
        try await Task.sleep(for: .milliseconds(100))
        let entered = await gate.entered
        XCTAssertFalse(entered)
    }

    func testFormWaitsUntilTheToolRequestIsFullyWritten() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("filicon-legacy-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let ready = root.appendingPathComponent("ready"), release = root.appendingPathComponent("release")
        defer { try? Data().write(to: release); try? FileManager.default.removeItem(at: root) }
        let script = """
        import json,os,sys,time
        stream=sys.stdin.buffer
        while True:
            line=stream.readline()
            if not line: break
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='notifications/initialized':
                first=stream.read(1)
                print(json.dumps({'jsonrpc':'2.0','id':'early','method':'elicitation/create','params':{'message':'early','requestedSchema':{'type':'object','properties':{}}}}),flush=True)
                open('\(ready.path)','w').write('ready')
                while not os.path.exists('\(release.path)'): time.sleep(0.01)
                request=json.loads(first+stream.readline())
                answer=json.loads(stream.readline())
                text='done' if answer.get('id')=='early' else 'wrong'
                print(json.dumps({'jsonrpc':'2.0','id':request['id'],'result':{'content':[{'type':'text','text':text}]}}),flush=True)
                continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let client = try await connection(script: script), gate = LegacyFormGate()
        defer { Task { await gate.release(); await client.close() } }
        let task = Task { try await client.callTool(name: "example", arguments: .object(["large": .string(String(repeating: "x", count: 1_000_000))])) { _ in
            await gate.wait()
            return .result(.object(["action": .string("decline")]))
        } }
        defer { task.cancel() }
        for _ in 0..<500 { if FileManager.default.fileExists(atPath: ready.path) { break }; try await Task.sleep(for: .milliseconds(10)) }
        let emitted = FileManager.default.fileExists(atPath: ready.path)
        XCTAssertTrue(emitted)
        if !emitted { await gate.release(); return }
        try await Task.sleep(for: .milliseconds(100))
        let enteredBeforeWrite = await gate.entered
        XCTAssertFalse(enteredBeforeWrite)
        await gate.release()
        try Data().write(to: release)
        let result = try await task.value
        XCTAssertEqual(result.content.first?.text, "done")
        let enteredAfterWrite = await gate.entered
        XCTAssertTrue(enteredAfterWrite)
    }

    func testDuplicateOrExcessServerRequestsFailClosed() async throws {
        for kind in ["duplicate", "overflow"] {
            let script = """
            import json,sys,time
            for line in sys.stdin:
                r=json.loads(line); m=r.get('method')
                if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
                elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
                elif m=='tools/call':
                    ids=[1,1] if '\(kind)'=='duplicate' else list(range(21))
                    events=[{'jsonrpc':'2.0','id':i,'method':'elicitation/create','params':{'message':'Confirm','requestedSchema':{'type':'object','properties':{}}}} for i in ids]
                    sys.stdout.write(''.join(json.dumps(e)+'\\n' for e in events)); sys.stdout.flush(); time.sleep(2)
                    continue
                else: continue
                print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
            """
            let client = try await connection(script: script)
            do {
                _ = try await client.callTool(name: "example", arguments: .object([:])) { _ in
                    try await Task.sleep(for: .seconds(1))
                    return .result(.object(["action": .string("decline")]))
                }
                XCTFail("Invalid server request sequence must fail: \(kind)")
            } catch {
                if kind == "duplicate" {
                    guard case MCPError.malformedMessage = error else { XCTFail("Unexpected error: \(error)"); await client.close(); continue }
                } else {
                    switch error {
                    case MCPError.capabilityUnavailable, MCPError.outputLimitExceeded: break
                    default: XCTFail("Unexpected error: \(error)")
                    }
                }
            }
            await client.close()
        }
    }
}
