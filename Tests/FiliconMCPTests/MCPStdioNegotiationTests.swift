import Foundation
import XCTest
@testable import FiliconMCP

final class MCPStdioNegotiationTests: XCTestCase {
    func testModernOnlyFormOptionDoesNotAdvertiseLegacyForms() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize':
                if 'elicitation' in r['params'].get('capabilities',{}): sys.exit(7)
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/list': out={'result':{'tools':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport,
                               supportsElicitationForm: true, supportsModernStdioForm: true)
        defer { Task { await client.close() } }
        try await client.connect()
        let tools = try await client.listTools()
        XCTAssertTrue(tools.isEmpty)
    }

    func testDualEraServerPrefersModernBeforeInitialize() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='server/discover': out={'result':{'resultType':'complete','supportedVersions':['2026-07-28','2025-11-25']}}
            elif m=='tools/list': out={'result':{'resultType':'complete','tools':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsModernStdioForm: true)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode
        XCTAssertEqual(mode, .modern)
        _ = try await client.listTools()
    }

    func testLegacyProbeErrorFallsBackOnSameProcess() async throws {
        let script = """
        import json,sys
        seen=False
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover':
                seen=True; out={'error':{'code':-32602,'message':'unknown method'}}
            elif m=='initialize':
                if not seen: sys.exit(7)
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/list': out={'result':{'tools':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode
        XCTAssertEqual(mode, .legacy)
        _ = try await client.listTools()
    }

    func testSilentLegacyProbeIgnoresOneLateResponseAndInitializes() async throws {
        let script = """
        import json,sys
        probe=None
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': probe=r['id']; continue
            if m=='initialize':
                if probe is None: sys.exit(7)
                print(json.dumps({'jsonrpc':'2.0','id':probe,'error':{'code':-32601,'message':'late'}}),flush=True)
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/list': out={'result':{'tools':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode
        XCTAssertEqual(mode, .legacy)
        _ = try await client.listTools()
    }

    func testModernVersionErrorDoesNotFallBackToInitialize() async throws {
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32022,'message':'unsupported','data':{'supported':['2099-01-01'],'requested':'2026-07-28'}}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do { try await client.connect(); XCTFail("A modern version error must not fall back to initialize") }
        catch let error as MCPError {
            guard case .unsupportedProtocol = error else { return XCTFail("Unexpected error: \(error)") }
        }
    }

    func testConcurrentConnectsShareOneDiscovery() async throws {
        let script = """
        import json,sys,time
        seen=False
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover':
                if seen: sys.exit(8)
                seen=True; time.sleep(0.1)
                out={'result':{'supportedVersions':['2026-07-28']}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        async let first: Void = client.connect()
        async let second: Void = client.connect()
        _ = try await (first, second)
        let mode = await client.mode
        XCTAssertEqual(mode, .modern)
    }

    func testCancellingDiscoveryDoesNotFallBackToInitialize() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-cancelled-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': open(sys.argv[1],'w').write('seen')
            if m=='initialize': open(sys.argv[1],'w').write('initialized')
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let task = Task { try await client.connect() }
        for _ in 0..<500 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        task.cancel()
        do { try await task.value; XCTFail("Cancelled discovery must not connect") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "seen")
    }

    func testServerExitingOnProbeRestartsOnceForLegacyHandshake() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-restarted-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        open(sys.argv[1],'a').write('start\\n')
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': sys.exit(1)
            if m=='initialize':
                print(json.dumps({'jsonrpc':'2.0','id':r['id'],'result':{'protocolVersion':'2025-11-25'}}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let mode = await client.mode
        XCTAssertEqual(mode, .legacy)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "start\nstart\n")
    }

    func testDoesNotRestartWhilePreviousProbeProcessStillRunning() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-live-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import os,signal,sys,time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        open(sys.argv[1],'a').write('start\\n')
        sys.stdin.readline()
        os.close(1)
        time.sleep(3)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do { try await client.connect(); XCTFail("A still-running child must not be replaced") } catch {}
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "start\n")
    }
}
