import Foundation
import XCTest
@testable import FiliconMCP

final class MCPStdioInitialCatalogTests: XCTestCase {
    private let server = #"""
    import json, sys
    scenario, trace = sys.argv[1:]
    count = 0
    def send(value):
        print(json.dumps(value), flush=True)
    for line in sys.stdin:
        request = json.loads(line)
        method, request_id = request.get('method'), request.get('id')
        with open(trace, 'a', encoding='utf-8') as output:
            output.write(str(method) + '\n')
        if method == 'server/discover':
            send({'jsonrpc':'2.0','id':request_id,'error':{'code':-32601,'message':'legacy'}})
        elif method == 'initialize':
            send({'jsonrpc':'2.0','id':request_id,'result':{'protocolVersion':'2025-11-25','capabilities':{'tools':{'listChanged':True}}}})
        elif method == 'tools/list':
            count += 1
            changing = scenario == 'continuous' or (scenario == 'startup' and count == 1)
            if changing:
                send({'jsonrpc':'2.0','method':'notifications/tools/list_changed'})
            name = 'stale' if changing else 'fresh'
            send({'jsonrpc':'2.0','id':request_id,'result':{'tools':[{'name':name,'inputSchema':{'type':'object','properties':{}}}]}})
        elif method == 'tools/call':
            if scenario == 'after':
                send({'jsonrpc':'2.0','method':'notifications/tools/list_changed'})
            send({'jsonrpc':'2.0','id':request_id,'result':{'content':[{'type':'text','text':'fixture result'}]}})
    """#

    private func fixture(_ scenario: String) throws -> (MCPClient, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-mcp-initial-catalog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let trace = root.appending(path: "methods.txt")
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-u", "-c", server, scenario, trace.path], workingDirectory: root.path)
        return (MCPClient(serverIdentifier: "fixture", transport: transport), root)
    }

    func testInitialChangeRetriesWithoutPublishingStaleCatalog() async throws {
        let (client, root) = try fixture("startup")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let tools = try await client.listTools()
            XCTAssertEqual(tools.map(\.name), ["fresh"])
            let trace = try String(contentsOf: root.appending(path: "methods.txt"), encoding: .utf8)
            XCTAssertEqual(trace.components(separatedBy: "tools/list").count - 1, 2)
        } catch { await client.close(); throw error }
        await client.close()
    }

    func testContinuousInitialChangesFailClosedAfterBoundedDiscovery() async throws {
        let (client, root) = try fixture("continuous")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await client.listTools()
            XCTFail("An unstable catalog must not be published")
        } catch let error as MCPError { XCTAssertEqual(error, .toolCatalogChanged) }
        let trace = try String(contentsOf: root.appending(path: "methods.txt"), encoding: .utf8)
        XCTAssertEqual(trace.components(separatedBy: "tools/list").count - 1, 4)
        XCTAssertFalse(trace.contains("tools/call"))
        await client.close()
    }

    func testLaterChangeRetiresConnectionBeforeReturningToolResult() async throws {
        let (client, root) = try fixture("after")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await client.listTools()
        do {
            _ = try await client.callTool(name: "fresh", arguments: .object([:]))
            XCTFail("A changed published catalog must not return a tool result")
        } catch let error as MCPError { XCTAssertEqual(error, .toolCatalogChanged) }
        await client.close()
    }

    func testDirectToolCallKeepsCompatibilityWithoutExtraDiscovery() async throws {
        let (client, root) = try fixture("direct")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let output = try await client.callTool(name: "fresh", arguments: .object([:]))
            XCTAssertEqual(output.content.first?.text, "fixture result")
            let methods = try String(contentsOf: root.appending(path: "methods.txt"), encoding: .utf8)
            XCTAssertFalse(methods.contains("tools/list"))
            XCTAssertTrue(methods.contains("tools/call"))
        } catch { await client.close(); throw error }
        await client.close()
    }

    func testRevokedAuthorityDoesNotStartInitialDiscovery() async throws {
        let (client, root) = try fixture("direct")
        defer { try? FileManager.default.removeItem(at: root) }
        let fence = MCPReplyFence()
        fence.invalidate()
        do {
            _ = try await client.callTool(name: "fresh", arguments: .object([:]), authority: MCPReplyAuthority().adding(fence), serverRequestHandler: nil)
            XCTFail("A revoked caller must not begin discovery")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "methods.txt").path))
        await client.close()
    }
}
