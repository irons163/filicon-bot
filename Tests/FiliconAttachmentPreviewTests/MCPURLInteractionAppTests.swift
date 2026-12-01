import AppKit
import SwiftUI
import Testing
import Vision
@testable import FiliconMCP
@testable import Filicon

private actor URLPresentationCapture {
    private(set) var forms: [MCPFormPresentation] = []
    private var revision: UInt64 = 0
    func update(_ revision: UInt64, _ forms: [MCPFormPresentation]) {
        guard revision > self.revision else { return }
        self.revision = revision; self.forms = forms
    }
}

private actor URLHTTPFixture: MCPHTTPGuardedDataLoading {
    let endpoint = URL(string: "https://fixture.example.test/mcp")!
    let modern: Bool
    let requiredError: Bool
    let discoveryMode: Int
    private(set) var requiredCalls = 0
    private var continuation: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var streamEvent: (@Sendable (Data) throws -> Void)?
    private var originalID = 0
    private let event = #"{"jsonrpc":"2.0","id":"web","method":"elicitation/create","params":{"mode":"url","message":"Connect account","url":"https://login.example.test/a?state=one","elicitationId":"id-1"}}"#
    init(modern: Bool, requiredError: Bool = false, discoveryMode: Int = 0) {
        self.modern = modern; self.requiredError = requiredError; self.discoveryMode = discoveryMode
    }
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        let data = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let id = object["id"] as? Int ?? 0
        switch object["method"] as? String {
        case "server/discover":
            if discoveryMode == 1 {
                return response(400, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32022,\"message\":\"unsupported\",\"data\":{\"requested\":\"2026-07-28\",\"supported\":[\"2025-11-25\"]}}}")
            }
            if discoveryMode == 2 {
                return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32601,\"message\":\"unknown\"}}")
            }
            return modern ? response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"supportedVersions\":[\"2026-07-28\"]}}") : response(400, "{}")
        case "initialize": return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"protocolVersion\":\"2025-11-25\"}}")
        case "notifications/initialized": return response(202, "")
        case "tools/list": return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"send\",\"inputSchema\":{\"type\":\"object\"}}]}}")
        case "tools/call" where !modern && requiredError:
            requiredCalls += 1
            if requiredCalls == 1 {
                return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"error\":{\"code\":-32042,\"message\":\"Connect\",\"data\":{\"elicitations\":[{\"mode\":\"url\",\"message\":\"Connect account\",\"url\":\"https://login.example.test/a?state=one\",\"elicitationId\":\"id-1\"}]}}}")
            }
            return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}")
        case "tools/call" where modern:
            let params = try #require(object["params"] as? [String: Any])
            if let answers = params["inputResponses"] as? [String: [String: String]] {
                #expect(answers == ["web": ["action": "accept"]]); #expect(params["requestState"] as? String == "opaque")
                return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"complete\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}")
            }
            return response(200, "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"resultType\":\"input_required\",\"requestState\":\"opaque\",\"inputRequests\":{\"web\":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"url\",\"message\":\"Connect account\",\"url\":\"https://login.example.test/a?state=one\"}}}}}")
        case nil:
            let answer = try #require(object["result"] as? [String: String])
            #expect(answer == ["action": "accept"])
            let final = "{\"jsonrpc\":\"2.0\",\"id\":\(originalID),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}}"
            try streamEvent?(Data(final.utf8))
            let body = "data: \(event)\n\ndata: \(final)\n\n"
            continuation?.resume(returning: response(200, body, sse: true)); continuation = nil
            return response(202, "")
        default: throw MCPError.unavailable("Unexpected fixture request")
        }
    }
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        let data = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        guard !modern, !requiredError, object["method"] as? String == "tools/call" else { return try await load(request) }
        originalID = try #require(object["id"] as? Int); streamEvent = onEvent
        try onEvent(Data(event.utf8))
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation = $0 }
        } onCancel: { Task { await self.cancel() } }
    }
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try authority.commit {}
        if let onEvent { return try await load(request, onEvent: onEvent) }
        return try await load(request)
    }
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try authority.commit {}
        return try await load(request)
    }
    func emitCompletion(_ id: String) throws {
        let body = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/elicitation/complete", "params": ["elicitationId": id]])
        try streamEvent?(body)
    }
    private func cancel() { continuation?.resume(throwing: CancellationError()); continuation = nil }
    private func response(_ status: Int, _ body: String, sse: Bool = false) -> MCPHTTPResponse {
        .init(data: Data(body.utf8), response: HTTPURLResponse(url: endpoint, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": sse ? "text/event-stream" : "application/json"])!)
    }
}

extension URLHTTPFixture: MCPLegacySSEDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        Issue.record("The streamable fixture must not fall back to old SSE")
        throw MCPError.unavailable("Unexpected fallback")
    }
}

@MainActor private final class URLBrowserCapture {
    var urls: [URL] = []
    var succeeds = true
    func open(_ url: URL) -> Bool { urls.append(url); return succeeds }
}

private func waitForURLPresentation(_ capture: URLPresentationCapture, opened: Bool = false) async throws -> MCPFormPresentation {
    for _ in 0..<500 {
        if let form = await capture.forms.first, form.urlOpened == opened { return form }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw MCPError.timeout
}

@Suite("MCP URL elicitation in App")
struct MCPURLInteractionAppTests {
    @Test(arguments: ["http", "stdio", "required"])
    @MainActor func completionNotificationIsAdvisory(mode: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-url-completion-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "notify"), responseMarker = root.appending(path: "responded")
        let script = """
        import json,sys,os,time,threading
        required = sys.argv[3] == 'required'
        def notify():
            while not os.path.exists(sys.argv[1]): time.sleep(0.01)
            for i in ['unrelated','id-1','id-1']:
                print(json.dumps({'jsonrpc':'2.0','method':'notifications/elicitation/complete','params':{'elicitationId':i}}),flush=True)
        threading.Thread(target=notify,daemon=True).start()
        count=0; pending=None
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call':
                count+=1
                if count>1: open(sys.argv[2],'w').write('retried'); out={'result':{'content':[{'type':'text','text':'done'}]}}
                elif required: out={'error':{'code':-32042,'message':'Required','data':{'elicitations':[{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'id-1'}]}}}
                else:
                    pending=r['id']; print(json.dumps({'jsonrpc':'2.0','id':900,'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'id-1'}}),flush=True); continue
            elif m is None and r.get('id')==900:
                if r.get('result') != {'action':'accept'}: sys.exit(12)
                open(sys.argv[2],'w').write('accepted')
                print(json.dumps({'jsonrpc':'2.0','id':pending,'result':{'content':[{'type':'text','text':'done'}]}}),flush=True); continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let fixture = URLHTTPFixture(modern: false)
        let client: MCPClient
        if mode == "http" {
            client = MCPClient(serverIdentifier: "fixture", transport: try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture), supportsElicitationForm: true, supportsElicitationURL: true)
        } else {
            let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path, responseMarker.path, mode])
            client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsLegacyStdioForm: true, supportsElicitationURL: true)
        }
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier, conversationIdentifier: target.conversationIdentifier)
        #expect(await broker.register(target, id: UUID(), fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work", argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await client.close() } }
        let initial = try await waitForURLPresentation(capture)
        #expect(!initial.serverReportedCompletion)
        #expect(await broker.openURLIfMatches(initial) { browser.open($0) })
        _ = try await waitForURLPresentation(capture, opened: true)
        if mode == "http" {
            try await fixture.emitCompletion("unrelated")
            try await fixture.emitCompletion("id-1")
            try await fixture.emitCompletion("id-1")
        } else { try Data().write(to: marker) }
        var completed: MCPFormPresentation?
        for _ in 0..<500 {
            if let form = await capture.forms.first, form.serverReportedCompletion { completed = form; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let reported = try #require(completed)
        #expect(reported.urlOpened)
        #expect(!FileManager.default.fileExists(atPath: responseMarker.path))
        #expect(await broker.resolveFormIfMatches(reported, resolution: .continueURL))
        let result = try await task.value
        #expect(result.content.first?.text == "done")
        if mode != "http" { #expect(FileManager.default.fileExists(atPath: responseMarker.path)) }
    }

    @Test(arguments: ["complete", "decline", "revoked"])
    @MainActor func legacyRequiredErrorRequiresReviewBeforeRetry(action: String) async throws {
        let root = TestScratch.directory.appending(path: "filicon-url-required-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "retried")
        let script = """
        import json,sys,os
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call' and not os.path.exists(sys.argv[1]):
                out={'error':{'code':-32042,'message':'External interaction required','data':{'elicitations':[{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'required-1'}]}}}
                open(sys.argv[1]+'.first','w').write('seen')
            elif m=='tools/call': out={'result':{'content':[{'type':'text','text':'done'}]}}
            else: continue
            if m=='tools/call' and os.path.exists(sys.argv[1]+'.first') and not os.path.exists(sys.argv[1]):
                os.rename(sys.argv[1]+'.first',sys.argv[1])
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path], environmentReferences: [:], workingDirectory: nil))
        let connection = try await DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }).connection(for: config)
        let client = try #require(connection as? MCPClient)
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                         conversationIdentifier: target.conversationIdentifier)
        #expect(await broker.register(target, id: UUID(), fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work",
                    argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await connection.close() } }
        let initial = try await waitForURLPresentation(capture)
        #expect(initial.retriesOriginalRequest)
        #expect(browser.urls.isEmpty)
        if action == "decline" {
            #expect(await broker.resolveFormIfMatches(initial, resolution: .decline))
        } else if action == "revoked" {
            fence.invalidate()
            #expect(await broker.openURLIfMatches(initial) { browser.open($0) } == false)
        } else {
            #expect(await broker.openURLIfMatches(initial) { browser.open($0) })
            let opened = try await waitForURLPresentation(capture, opened: true)
            #expect(await broker.resolveFormIfMatches(opened, resolution: .continueURL))
        }
        if action == "complete" {
            let result = try await task.value
            #expect(result.content.first?.text == "done")
            #expect(browser.urls.count == 1)
        } else {
            do { _ = try await task.value; Issue.record("Declined or revoked interaction must not retry") } catch {}
            #expect(browser.urls.isEmpty)
        }
    }

    @Test @MainActor func modernServerExitRevokesDisplayedURLBeforeBrowserHandoff() async throws {
        let root = TestScratch.directory.appending(path: "filicon-mcp-url-exit-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "exit")
        let script = """
        import json,sys,time,os
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}}
            elif m=='tools/call':
                out={'result':{'resultType':'input_required','inputRequests':{'web':{'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a'}}}}}
                print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
                for _ in range(500):
                    if os.path.exists(sys.argv[1]): sys.exit(0)
                    time.sleep(0.01)
                sys.exit(2)
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let transport = MCPStdioTransport(executable: "/usr/bin/python3", arguments: ["-c", script, marker.path])
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsModernStdioForm: true, supportsElicitationURL: true)
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                         conversationIdentifier: target.conversationIdentifier)
        #expect(await broker.register(target, id: UUID(), fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work",
                    argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await client.close() } }
        let initial = try await waitForURLPresentation(capture)
        let retirement = try #require(await transport.retirementFence())
        try Data().write(to: marker)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await retirement.waitForInvalidation() }
            group.addTask { try await Task.sleep(for: .seconds(5)); throw MCPError.timeout }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        #expect(await broker.openURLIfMatches(initial) { browser.open($0) } == false)
        #expect(browser.urls.isEmpty)
        for _ in 0..<500 {
            if await capture.forms.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await capture.forms.isEmpty, "The expired URL request must disappear")
        do { _ = try await task.value; Issue.record("A retired connection must not accept the URL request") }
        catch {}
    }

    @Test(arguments: [false, true])
    @MainActor func cancelledTransportCannotOpenAnAlreadyDisplayedURL(modern: Bool) async throws {
        let script = """
        import json,sys,time
        modern = \(modern ? "True" : "False")
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method')
            if m=='server/discover': out={'result':{'supportedVersions':['2026-07-28']}} if modern else {'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize': out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call' and modern:
                out={'result':{'resultType':'input_required','requestState':'opaque','inputRequests':{'web':{'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a'}}}}}
            elif m=='tools/call':
                print(json.dumps({'jsonrpc':'2.0','id':900,'method':'elicitation/create','params':{'mode':'url','message':'Connect','url':'https://login.example.test/a','elicitationId':'id-1'}}),flush=True)
                time.sleep(0.6)
                print(json.dumps({'jsonrpc':'2.0','method':'notifications/cancelled','params':{'requestId':900}}),flush=True)
                out={'result':{'content':[]}}
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let connection = try await DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }).connection(for: config)
        let client = try #require(connection as? MCPClient)
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                         conversationIdentifier: target.conversationIdentifier)
        let registration = UUID()
        #expect(await broker.register(target, id: registration, fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work",
                    argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await connection.close() } }
        let initial = try await waitForURLPresentation(capture)
        if modern { task.cancel() }
        _ = try? await task.value
        #expect(await broker.openURLIfMatches(initial) { browser.open($0) } == false)
        #expect(browser.urls.isEmpty)
    }

    @Test(arguments: [(false, false, false, 0), (true, false, false, 0), (false, true, false, 0), (false, false, true, 0), (false, true, true, 0), (true, false, true, 0), (false, false, true, 1), (false, true, true, 2)])
    @MainActor func reviewedURLRunsThroughHTTPTransport(mode: (Bool, Bool, Bool, Int)) async throws {
        let (modern, requiredError, compatible, discoveryMode) = mode
        let fixture = URLHTTPFixture(modern: modern, requiredError: requiredError, discoveryMode: discoveryMode)
        let transport: any MCPTransport
        if compatible {
            transport = try MCPLegacyCompatibleTransport(endpoint: fixture.endpoint, headerReferences: [:],
                resolver: { _ in "unused" }, authorizationResolver: nil, authorizationRefresher: nil, loader: fixture)
        } else { transport = try MCPHTTPTransport(endpoint: fixture.endpoint, loader: fixture) }
        let client = MCPClient(serverIdentifier: "fixture", transport: transport, supportsElicitationForm: true, supportsElicitationURL: true)
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                         conversationIdentifier: target.conversationIdentifier)
        let registration = UUID()
        #expect(await broker.register(target, id: registration, fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work",
                    argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await client.close() } }
        let initial = try await waitForURLPresentation(capture)
        #expect(browser.urls.isEmpty)
        #expect(initial.retriesOriginalRequest == requiredError)
        if requiredError { #expect(await fixture.requiredCalls == 1) }
        #expect(await broker.openURLIfMatches(initial) { browser.open($0) })
        let opened = try await waitForURLPresentation(capture, opened: true)
        #expect(await broker.resolveFormIfMatches(opened, resolution: .continueURL))
        let result = try await task.value
        #expect(result.content.first?.text == "done")
        #expect(browser.urls.map(\.absoluteString) == ["https://login.example.test/a?state=one"])
        if requiredError { #expect(await fixture.requiredCalls == 2) }
    }

    @Test(arguments: ["en", "zh-Hant"], [(false, false), (true, false), (false, true), (true, true)])
    @MainActor func urlReviewRendersAddressHostAndDecision(language: String, appearance: (Bool, Bool)) async throws {
        let (opened, dark) = appearance
        try await withUIAsyncRenderTurn(language: language) {
            let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                       toolName: "send", arguments: .object([:]), generation: 0)
            let url = try MCPElicitationURL(params: .object(["mode": .string("url"), "message": .string("Connect your account"),
                "url": .string("https://login.example.test/connect?state=reviewable")]), requiresElicitationID: false)
            let form = try MCPElicitationForm(params: .object(["message": .string("URL"),
                "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])]))
            let presentation = MCPFormPresentation(id: UUID(), target: target, serverName: "Fixture", accountName: "Work",
                argumentsSummary: "{}", form: form, expiresAt: Date().addingTimeInterval(60), urlRequest: url,
                urlOpened: opened, retriesOriginalRequest: opened, serverReportedCompletion: opened)
            let host = NSHostingView(rootView: MCPFormCard(presentation: presentation) { _ in Issue.record("Render must not open browser") }
                .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: 380).background(Color(nsColor: .windowBackgroundColor)))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let size = host.fittingSize
            host.frame = .init(origin: .zero, size: size)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host; defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let output = ProcessInfo.processInfo.environment["FILICON_UI_REVIEW_OUTPUT"] {
                let directory = URL(fileURLWithPath: output)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "mcp-url-\(language)-\(opened)-\(dark ? "dark" : "light").png"))
            }
            let recognition = VNRecognizeTextRequest(); recognition.recognitionLevel = .accurate
            recognition.recognitionLanguages = ["en-US"]
            try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([recognition])
            let text = (recognition.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ").lowercased()
            #expect(text.contains("login.example.test"), "The host must be visible: \(text)")
            #expect(text.contains("fixture"), "The requesting server must be visible: \(text)")
            if language == "en" {
                #expect(text.contains(opened ? "continue after finishing" : "open in browser"), "The correct decision must be visible: \(text)")
                #expect(text.contains("decline")); #expect(text.contains("cancel"))
                if opened {
                    #expect(text.contains("retry the original request"), "The original request retry must be disclosed: \(text)")
                    #expect(text.contains("server reports this step"), "The server's unverified report must be visible: \(text)")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    @MainActor func realStdioRequestReachesReviewedURLAndReturnsOnlyAfterContinue(modern: Bool) async throws {
        let script = """
        import json,sys
        modern = \(modern ? "True" : "False")
        pending = None
        for line in sys.stdin:
            r=json.loads(line); m=r.get('method'); p=r.get('params',{})
            if m=='server/discover':
                if modern:
                    if 'url' not in p['_meta']['io.modelcontextprotocol/clientCapabilities']['elicitation']: sys.exit(21)
                    out={'result':{'supportedVersions':['2026-07-28']}}
                else: out={'error':{'code':-32601,'message':'legacy'}}
            elif m=='initialize':
                if 'url' not in p['capabilities']['elicitation']: sys.exit(22)
                out={'result':{'protocolVersion':'2025-11-25'}}
            elif m=='tools/call' and modern and 'inputResponses' not in p:
                out={'result':{'resultType':'input_required','requestState':'opaque','inputRequests':{'web':{'method':'elicitation/create','params':{'mode':'url','message':'Connect account','url':'https://login.example.test/a?state=one'}}}}}
            elif m=='tools/call' and modern:
                if p.get('requestState')!='opaque' or p.get('inputResponses')!={'web':{'action':'accept'}}: sys.exit(23)
                out={'result':{'resultType':'complete','content':[{'type':'text','text':'done'}]}}
            elif m=='tools/call':
                pending=r['id']; print(json.dumps({'jsonrpc':'2.0','id':900,'method':'elicitation/create','params':{'mode':'url','message':'Connect account','url':'https://login.example.test/a?state=one','elicitationId':'id-1'}}),flush=True); continue
            elif m is None and r.get('id')==900:
                if r.get('result')!={'action':'accept'}: sys.exit(24)
                print(json.dumps({'jsonrpc':'2.0','id':pending,'result':{'content':[{'type':'text','text':'done'}]}}),flush=True); continue
            else: continue
            print(json.dumps({'jsonrpc':'2.0','id':r['id'],**out}),flush=True)
        """
        let config = try MCPServerConfig(identifier: "fixture", displayName: "Fixture",
            transport: .stdio(executable: "/usr/bin/python3", arguments: ["-c", script], environmentReferences: [:], workingDirectory: nil))
        let connection = try await DefaultMCPConnectionFactory(secretResolver: { _ in "unused" }).connection(for: config)
        let client = try #require(connection as? MCPClient)
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), fence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in Task { await capture.update(revision, values) } })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        let ticket = await broker.ticket(serverIdentifier: target.serverIdentifier, accountIdentifier: target.accountIdentifier,
                                         conversationIdentifier: target.conversationIdentifier)
        let registration = UUID()
        #expect(await broker.register(target, id: registration, fence: fence, ticket: ticket))
        let task = Task {
            try await client.callTool(name: "send", arguments: .object([:]), authority: ticket.authority.adding(fence)) { request in
                try await broker.handleElicitation(request, target: target, serverName: "Fixture", accountName: "Work",
                    argumentsSummary: "{}", ticket: ticket, replyFence: fence)
            }
        }
        defer { task.cancel(); Task { _ = await broker.cancelAll(); await connection.close() } }
        let initial = try await waitForURLPresentation(capture)
        #expect(initial.urlRequest?.originalURL == "https://login.example.test/a?state=one")
        #expect(browser.urls.isEmpty)
        #expect(await broker.openURLIfMatches(initial) { browser.open($0) })
        let opened = try await waitForURLPresentation(capture, opened: true)
        #expect(await broker.resolveFormIfMatches(opened, resolution: .continueURL))
        let result = try await task.value
        #expect(result.content.first?.text == "done")
        #expect(browser.urls.map(\.absoluteString) == ["https://login.example.test/a?state=one"])
    }

    @Test(arguments: ["complete", "decline", "cancel", "revoked", "browser-failure"])
    @MainActor func explicitConsentAndRevocation(action: String) async throws {
        let capture = URLPresentationCapture(), browser = URLBrowserCapture(), transportFence = MCPReplyFence()
        let broker = AppMCPApprovalBroker(onFormsChange: { revision, values in
            Task { await capture.update(revision, values) }
        })
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        await broker.register(target)
        let request = try MCPElicitationURL(params: .object(["mode": .string("url"), "message": .string("Connect your account"),
            "url": .string("https://login.example.test/connect?state=abc")]), requiresElicitationID: false)
        let form = try MCPElicitationForm(params: .object(["message": .string("URL"),
            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])]))
        let presentation = MCPFormPresentation(id: UUID(), target: target, serverName: "Fixture", accountName: "Work",
            argumentsSummary: "{}", form: form, expiresAt: Date().addingTimeInterval(60), urlRequest: request)
        let task = Task { await broker.requestForm(presentation, handoffAuthority: MCPReplyAuthority().adding(transportFence)) }
        defer { task.cancel(); Task { _ = await broker.cancelAll() } }
        let initial = try await waitForURLPresentation(capture)
        #expect(browser.urls.isEmpty)
        #expect(await broker.resolveFormIfMatches(initial, resolution: .continueURL) == false)
        if action == "decline" || action == "cancel" {
            #expect(await broker.resolveFormIfMatches(initial, resolution: action == "decline" ? .decline : .cancel))
            let outcome = await task.value
            if action == "decline" { guard case .declined = outcome else { Issue.record("Expected decline"); return } }
            else { guard case .cancelled = outcome else { Issue.record("Expected cancel"); return } }
            #expect(browser.urls.isEmpty)
            return
        }
        if action == "revoked" { transportFence.invalidate() }
        if action == "browser-failure" { browser.succeeds = false }
        let opened = await broker.openURLIfMatches(initial) { browser.open($0) }
        if action == "revoked" || action == "browser-failure" {
            #expect(!opened)
            #expect(browser.urls.count == (action == "revoked" ? 0 : 1))
            #expect(await broker.resolveFormIfMatches(initial, resolution: .continueURL) == false)
            _ = await broker.cancelAll()
            guard case .invalidated = await task.value else { Issue.record("Expected invalidation"); return }
            return
        }
        #expect(opened)
        #expect(browser.urls == [request.url])
        let updated = try await waitForURLPresentation(capture, opened: true)
        #expect(await broker.openURLIfMatches(updated) { browser.open($0) } == false)
        #expect(await broker.resolveFormIfMatches(updated, resolution: .continueURL))
        guard case .acceptedURL = await task.value else { Issue.record("Expected URL acceptance without content"); return }
        #expect(browser.urls.count == 1)
    }

    @Test @MainActor func unsupportedTransportCannotPresentURL() async throws {
        let broker = AppMCPApprovalBroker()
        let target = MCPCallTarget(serverIdentifier: "fixture", accountIdentifier: "work", conversationIdentifier: UUID().uuidString,
                                   toolName: "send", arguments: .object([:]), generation: 0)
        await broker.register(target)
        let url = try MCPElicitationURL(params: .object(["mode": .string("url"), "message": .string("Connect"),
            "url": .string("https://login.example.test/")]), requiresElicitationID: false)
        let form = try MCPElicitationForm(params: .object(["message": .string("URL"),
            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])])]))
        let presentation = MCPFormPresentation(id: UUID(), target: target, serverName: "Fixture", accountName: "Work",
            argumentsSummary: "{}", form: form, expiresAt: Date().addingTimeInterval(60), urlRequest: url)
        guard case .invalidated = await broker.requestForm(presentation) else { Issue.record("Missing handoff authority must fail"); return }
    }
}
