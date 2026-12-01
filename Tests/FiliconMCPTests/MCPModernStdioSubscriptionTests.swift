import Foundation
import XCTest
@testable import FiliconMCP

private actor StdioSubscriptionFactory: MCPConnectionFactory {
    let script: String
    private(set) var clients: [MCPClient] = []
    init(script: String) { self.script = script }
    func connection(for config: MCPServerConfig) async throws -> any MCPConnection {
        let client = MCPClient(serverIdentifier: config.identifier,
            transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "good"]))
        clients.append(client)
        return client
    }
}

final class MCPModernStdioSubscriptionTests: XCTestCase {
    func testCancellingPendingResourceAcknowledgmentPreservesOtherWatches() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-resource-pending-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        subs={}; cancels=0
        def send(v): print(json.dumps(v),flush=True)
        def event(i,method,extra):
          p={'_meta':{'io.modelcontextprotocol/subscriptionId':i}}; p.update(extra)
          send({'jsonrpc':'2.0','method':method,'params':p})
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='subscriptions/listen':
            flags=r['params']['notifications']; subs[i]=flags
            if 'fixture://pending' in flags.get('resourceSubscriptions',[]): open(sys.argv[1],'w').write('received')
            else: event(i,'notifications/subscriptions/acknowledged',{'notifications':flags})
          elif m=='notifications/cancelled':
            old=r['params']['requestId']; flags=subs.pop(old,{}); cancels+=1
            if 'fixture://pending' in flags.get('resourceSubscriptions',[]):
              event(old,'notifications/subscriptions/acknowledged',{'notifications':flags})
              event(old,'notifications/resources/updated',{'uri':'fixture://pending'})
              send({'jsonrpc':'2.0','id':old,'result':{'resultType':'complete','_meta':{'io.modelcontextprotocol/subscriptionId':old}}})
          elif m=='resources/list':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','resources':[{'uri':'fixture://status','name':str(cancels)}]}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let otherValue = try await client.watchResource(uri: "fixture://other", authority: .init())
        let other = try XCTUnwrap(otherValue)
        let pending = Task { try await client.watchResource(uri: "fixture://pending", authority: .init()) }
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        pending.cancel()
        do { _ = try await pending.value; XCTFail("The cancelled watch must not be returned") } catch {}
        let status = try await client.listResources()
        XCTAssertEqual(status.first?.name, "1")
        try await client.checkHealth()
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        let next = try await client.watchResource(uri: "fixture://next", authority: .init())
        XCTAssertNotNil(next)
        next?.cancel(); other.cancel()
    }

    func testCancelledPendingSubscriptionRejectsForeignLateAcknowledgment() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-resource-bad-ack-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='subscriptions/listen': open(sys.argv[1],'w').write('received')
          elif m=='notifications/cancelled':
            old=r['params']['requestId']
            send({'jsonrpc':'2.0','method':'notifications/subscriptions/acknowledged','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':old},'notifications':{'resourceSubscriptions':['fixture://foreign']}}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let pending = Task { try await client.watchResource(uri: "fixture://pending", authority: .init()) }
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        pending.cancel()
        do { _ = try await pending.value; XCTFail("The cancelled watch must not be returned") } catch {}
        for _ in 0..<300 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A late acknowledgment for a foreign URI must retire the transport")
    }

    func testCancelledPendingSubscriptionRejectsUpdateBeforeAcknowledgment() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-resource-early-update-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let script = """
        import json,sys
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='subscriptions/listen': open(sys.argv[1],'w').write('received')
          elif m=='notifications/cancelled':
            old=r['params']['requestId']
            send({'jsonrpc':'2.0','method':'notifications/resources/updated','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':old},'uri':'fixture://pending'}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let pending = Task { try await client.watchResource(uri: "fixture://pending", authority: .init()) }
        for _ in 0..<300 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        pending.cancel()
        do { _ = try await pending.value; XCTFail("The cancelled watch must not be returned") } catch {}
        for _ in 0..<300 {
            do { try await client.checkHealth() } catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A resource update before its acknowledgment must retire the transport")
    }

    func testRevokedResourceSubscriptionBeforeHandoffDoesNotSendCancellation() async throws {
        let script = """
        import json,sys
        listens=0; cancellations=0
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='subscriptions/listen': listens+=1
          elif m=='notifications/cancelled': cancellations+=1
          elif m=='resources/list':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','resources':[{'uri':'fixture://status','name':str(listens)+':'+str(cancellations)}]}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let revoked = MCPReplyFence(); revoked.invalidate()
        let rpc = MCPRPCRequest(id: 900, method: "subscriptions/listen", params: .object([
            "notifications": .object(["resourceSubscriptions": .array([.string("fixture://pending")])])]))
        do {
            _ = try await transport.startModernResourceSubscription(rpc, uri: "fixture://pending", authority: MCPReplyAuthority().adding(revoked))
            XCTFail("A revoked subscription must not start")
        } catch {}
        let status = try await client.listResources()
        XCTAssertEqual(status.first?.name, "0:0")
        try await client.checkHealth()
    }

    func testTimedOutResourceAcknowledgmentKeepsConnectionUsable() async throws {
        let script = """
        import json,sys
        cancellations=0
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='notifications/cancelled': cancellations+=1
          elif m=='resources/list':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','resources':[{'uri':'fixture://status','name':str(cancellations)}]}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do {
            _ = try await client.watchResource(uri: "fixture://pending", authority: .init())
            XCTFail("An unacknowledged subscription must time out")
        } catch { XCTAssertEqual(error as? MCPError, .timeout) }
        let status = try await client.listResources()
        XCTAssertEqual(status.first?.name, "1")
        try await client.checkHealth()
    }
    func testModernStdioListStatusReflectsAcknowledgedFilter() async throws {
        let script = """
        import json,sys
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'listChanged':True}}}})
          elif m=='subscriptions/listen':
            flags={} if sys.argv[1]=='reject' else {'resourcesListChanged':True}
            send({'jsonrpc':'2.0','method':'notifications/subscriptions/acknowledged','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':i},'notifications':flags}})
        """
        for rejected in [false, true] {
            let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, rejected ? "reject" : "accept"]))
            try await client.connect()
            let available = await client.listMonitoringAvailable(.resources)
            XCTAssertEqual(available, !rejected)
            await client.close()
        }
    }
    func testCancelledResourceSubscriptionCannotMaskAnotherNotificationType() async throws {
        let script = """
        import json,sys
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'subscribe':True}}}})
          elif m=='subscriptions/listen':
            send({'jsonrpc':'2.0','method':'notifications/subscriptions/acknowledged','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':i},'notifications':r['params']['notifications']}})
          elif m=='notifications/cancelled':
            send({'jsonrpc':'2.0','method':'notifications/tools/list_changed','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':r['params']['requestId']}}})
        """
        let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script]))
        defer { Task { await client.close() } }
        let value = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(value)
        watch.cancel()
        for _ in 0..<200 {
            do { try await client.checkHealth() }
            catch { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A foreign notification on a cancelled stream must close the transport")
    }
    func testLegacyStdioSubscribesBeforeReadAndReceivesResourceUpdates() async throws {
        let script = """
        import json,sys
        subscribed=set()
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover': send({'jsonrpc':'2.0','id':i,'error':{'code':-32601,'message':'unknown'}})
          elif m=='initialize': send({'jsonrpc':'2.0','id':i,'result':{'protocolVersion':'2025-11-25','capabilities':{'resources':{'subscribe':True}},'serverInfo':{'name':'fixture','version':'1'}}})
          elif m=='resources/subscribe': subscribed.add(r['params']['uri']); send({'jsonrpc':'2.0','id':i,'result':{}})
          elif m=='resources/unsubscribe': subscribed.discard(r['params']['uri']); send({'jsonrpc':'2.0','id':i,'result':{}})
          elif m=='resources/read':
            if 'fixture://one' in subscribed: send({'jsonrpc':'2.0','method':'notifications/resources/updated','params':{'uri':'fixture://one'}})
            send({'jsonrpc':'2.0','id':i,'result':{'contents':[{'uri':'fixture://one','text':'ok'}]}})
        """
        let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script]))
        defer { Task { await client.close() } }
        let value = try await client.watchResource(uri: "fixture://one", authority: .init())
        let watch = try XCTUnwrap(value)
        _ = try await client.readResource(uri: "fixture://one")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(watch.fence).commit {})
        try await client.checkHealth()
        watch.cancel()
    }
    func testModernStdioDemultiplexesResourceSubscriptionsAndIgnoresLateCancelledEvents() async throws {
        let script = """
        import json,sys
        subs={}; cancelled=0
        def send(v): print(json.dumps(v),flush=True)
        def event(i,method,extra):
          p={'_meta':{'io.modelcontextprotocol/subscriptionId':i}}; p.update(extra)
          send({'jsonrpc':'2.0','method':method,'params':p})
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'listChanged':True,'subscribe':True}}}})
          elif m=='subscriptions/listen':
            flags=r['params']['notifications']; subs[i]=flags
            event(i,'notifications/subscriptions/acknowledged',{'notifications':flags})
          elif m=='notifications/cancelled':
            old=r['params']['requestId']; flags=subs.pop(old,{}); cancelled+=1
            uris=flags.get('resourceSubscriptions',[])
            if uris: event(old,'notifications/resources/updated',{'uri':uris[0]})
          elif m=='resources/read':
            for key,flags in list(subs.items()):
              if 'fixture://one' in flags.get('resourceSubscriptions',[]): event(key,'notifications/resources/updated',{'uri':'fixture://one'})
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','contents':[{'uri':'fixture://trigger','text':'done'}]}})
          elif m=='resources/list':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','resources':[{'uri':'fixture://status','name':str(cancelled)}]}})
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        try await client.connect()
        let a = try await client.watchResource(uri: "fixture://one", authority: .init())
        let b = try await client.watchResource(uri: "fixture://one", authority: .init())
        let c = try await client.watchResource(uri: "fixture://two", authority: .init())
        let first = try XCTUnwrap(a), second = try XCTUnwrap(b), other = try XCTUnwrap(c)
        first.cancel()
        _ = try await client.readResource(uri: "fixture://trigger")
        XCTAssertThrowsError(try MCPReplyAuthority().adding(second.fence).commit {})
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        second.cancel()
        var count = "0"
        for _ in 0..<200 {
            count = try await client.listResources().first?.name ?? "0"
            if count == "1" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(count, "1")
        try await client.checkHealth()
        XCTAssertNoThrow(try MCPReplyAuthority().adding(other.fence).commit {})
        other.cancel()
    }
    func testModernStdioContentNotificationsDoNotRetireConnection() async throws {
        let script = """
        import json,sys
        sub=None
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover':
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'resources':{'listChanged':True},'prompts':{'listChanged':True}}}})
          elif m=='subscriptions/listen':
            sub=i
            send({'jsonrpc':'2.0','method':'notifications/subscriptions/acknowledged','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':i},'notifications':{'resourcesListChanged':True,'promptsListChanged':True}}})
          elif m=='resources/list':
            for name in ['resources','prompts']:
              send({'jsonrpc':'2.0','method':'notifications/'+name+'/list_changed','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':sub}}})
            send({'jsonrpc':'2.0','id':i,'result':{'resultType':'complete','resources':[]}})
        """
        let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script]))
        defer { Task { await client.close() } }
        try await client.connect()
        let resources = await client.contentListFence(.resources), prompts = await client.contentListFence(.prompts)
        let listed = try await client.listResources()
        XCTAssertEqual(listed, [])
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await client.checkHealth()
    }

    func testLegacyStdioReceivesUnsolicitedContentChanges() async throws {
        let script = """
        import json,sys
        def send(v): print(json.dumps(v),flush=True)
        for line in sys.stdin:
          r=json.loads(line); m=r.get('method'); i=r.get('id')
          if m=='server/discover': send({'jsonrpc':'2.0','id':i,'error':{'code':-32601,'message':'unknown'}})
          elif m=='initialize': send({'jsonrpc':'2.0','id':i,'result':{'protocolVersion':'2025-11-25','capabilities':{'resources':{'listChanged':True},'prompts':{'listChanged':True}},'serverInfo':{'name':'fixture','version':'1'}}})
          elif m=='resources/list':
            for name in ['resources','prompts']: send({'jsonrpc':'2.0','method':'notifications/'+name+'/list_changed'})
            send({'jsonrpc':'2.0','id':i,'result':{'resources':[]}})
        """
        let client = MCPClient(serverIdentifier: "fixture", transport: MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script]))
        defer { Task { await client.close() } }
        try await client.connect()
        let resources = await client.contentListFence(.resources), prompts = await client.contentListFence(.prompts)
        let listed = try await client.listResources()
        XCTAssertEqual(listed, [])
        XCTAssertThrowsError(try MCPReplyAuthority().adding(resources).commit {})
        XCTAssertThrowsError(try MCPReplyAuthority().adding(prompts).commit {})
        try await client.checkHealth()
    }
    private let script = """
    import json,sys,time,threading,os
    mode=sys.argv[1]
    sub=None
    def send(value): print(json.dumps(value),flush=True)
    def event(method,ident,extra=None):
        params={'_meta':{'io.modelcontextprotocol/subscriptionId':ident}}
        if extra is not None: params['notifications']=extra
        send({'jsonrpc':'2.0','method':method,'params':params})
    for line in sys.stdin:
        r=json.loads(line); m=r.get('method'); rid=r.get('id')
        if m=='server/discover':
            send({'jsonrpc':'2.0','id':rid,'result':{'resultType':'complete','supportedVersions':['2026-07-28'],'capabilities':{'tools':{'listChanged':True}}}})
        elif m=='subscriptions/listen':
            sub=rid
            if mode=='noack':
                open(sys.argv[2],'w').write('received')
                continue
            event('notifications/subscriptions/acknowledged',rid+1 if mode=='wrong' else rid,{'toolsListChanged':True})
        elif m=='tools/list':
            if sub is None:
                send({'jsonrpc':'2.0','id':rid,'error':{'code':-32021,'message':'subscription required'}})
            else:
                if mode=='samebatch':
                    response={'jsonrpc':'2.0','id':rid,'result':{'resultType':'complete','tools':[{'name':'send','inputSchema':{'type':'object'}}]}}
                    change={'jsonrpc':'2.0','method':'notifications/tools/list_changed','params':{'_meta':{'io.modelcontextprotocol/subscriptionId':sub}}}
                    os.write(1,(json.dumps(response)+'\\n'+json.dumps(change)+'\\n').encode())
                    continue
                send({'jsonrpc':'2.0','id':rid,'result':{'resultType':'complete','tools':[{'name':'send','inputSchema':{'type':'object'}}]}})
                def changed():
                    time.sleep(.25)
                    event('notifications/tools/list_changed',sub+1 if mode=='badchange' else sub)
                threading.Thread(target=changed,daemon=True).start()
        elif m=='tools/call':
            send({'jsonrpc':'2.0','id':rid,'result':{'resultType':'complete','content':[]}})
    """

    func testSubscriptionAcknowledgedBeforeCatalogAndChangeRetiresConnection() async throws {
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "good"])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        let tools = try await client.listTools()
        XCTAssertEqual(tools.map(\.name), ["send"])
        for _ in 0..<300 {
            do { try await client.checkHealth() }
            catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("A correlated change must retire the connection")
    }

    func testWrongSubscriptionIDDoesNotExposeCatalog() async throws {
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "wrong"])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do { _ = try await client.listTools(); XCTFail("A mismatched acknowledgment must fail") }
        catch { XCTAssertEqual(error as? MCPError, .malformedMessage("Invalid subscription correlation")) }
    }

    func testWrongChangeIDFailsClosed() async throws {
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "badchange"])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        _ = try await client.listTools()
        for _ in 0..<300 {
            do { try await client.checkHealth() }
            catch { XCTAssertEqual(error as? MCPError, .malformedMessage("Invalid subscription correlation")); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("An uncorrelated change must close the connection")
    }

    func testChangeFollowingCatalogInSameReadRejectsCatalog() async throws {
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "samebatch"])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        defer { Task { await client.close() } }
        do { _ = try await client.listTools(); XCTFail("A change in the same read must invalidate the catalog") }
        catch { XCTAssertEqual(error as? MCPError, .toolCatalogChanged) }
    }

    func testServiceRediscoversAfterStdioNotification() async throws {
        let factory = StdioSubscriptionFactory(script: script), service = MCPService(factory: factory)
        try await service.replaceConfigs([MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: [], environmentReferences: [:], workingDirectory: nil))])
        defer { Task { await service.disconnectAll() } }
        let first = await service.catalog(), oldVersion = try XCTUnwrap(first.configurationVersions["fixture"])
        XCTAssertEqual(first.tools.map(\.name), ["send"])
        let clients = await factory.clients
        let client = try XCTUnwrap(clients.first)
        var retired = false
        for _ in 0..<300 {
            do { try await client.checkHealth() } catch { retired = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(retired)
        let next = await service.catalog()
        XCTAssertEqual(next.tools.map(\.name), ["send"])
        XCTAssertNotEqual(next.configurationVersions["fixture"], oldVersion)
        let updated = await factory.clients
        XCTAssertEqual(updated.count, 2)
    }

    func testClosingBeforeAcknowledgmentUnblocksConnect() async throws {
        let marker = FileManager.default.temporaryDirectory.appending(path: "mcp-stdio-sub-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, "noack", marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport)
        let done = expectation(description: "closed connection unblocks")
        let task = Task { defer { done.fulfill() }; try await client.connect() }
        for _ in 0..<300 { if FileManager.default.fileExists(atPath: marker.path) { break }; try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        await client.close()
        await fulfillment(of: [done], timeout: 1)
        do { try await task.value; XCTFail("Closed connection cannot succeed") } catch {}
    }
}
