import Foundation

private struct MCPLegacySSEServerCancellation: Decodable {
    struct Parameters: Decodable { let requestId: MCPServerRequestID }
    let params: Parameters
}

private final class MCPLegacySSEServerRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MCPServerRequestID: MCPReplyFence] = [:]
    private var closed = false
    func register(_ id: MCPServerRequestID) throws -> MCPReplyFence {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { throw MCPError.cancelled }
        guard values.count < 32, values[id] == nil else {
            throw MCPError.malformedMessage("Duplicate or excessive legacy SSE server requests")
        }
        let fence = MCPReplyFence(); values[id] = fence; return fence
    }
    func cancel(_ id: MCPServerRequestID) {
        lock.lock(); let fence = values.removeValue(forKey: id); lock.unlock()
        fence?.invalidate()
    }
    func finish(_ id: MCPServerRequestID, fence: MCPReplyFence) -> Bool {
        lock.lock()
        guard values[id] === fence else { lock.unlock(); return false }
        values.removeValue(forKey: id); lock.unlock()
        fence.invalidate(); return true
    }
    func invalidateAll() {
        lock.lock(); closed = true; let fences = Array(values.values); values.removeAll(); lock.unlock()
        for fence in fences { fence.invalidate() }
    }
}

private struct MCPLegacySSEClientCancellation: Encodable {
    struct Parameters: Encodable { let requestId: Int; let reason = "Client cancelled request" }
    let jsonrpc = "2.0"
    let method = "notifications/cancelled"
    let params: Parameters
}

/// Observes responses at stream receipt, before the actor's event queue can delay them.
private final class MCPLegacySSEClientResponses: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (id: Int, fence: MCPReplyFence)?

    func install(id: Int, fence: MCPReplyFence) {
        lock.lock(); defer { lock.unlock() }
        current = (id, fence)
    }
    func observe(_ data: Data) {
        guard let reply = try? JSONDecoder().decode(MCPRPCResponse.self, from: data),
              reply.jsonrpc == "2.0", let id = reply.id,
              (reply.result == nil) != (reply.error == nil) else { return }
        lock.lock(); defer { lock.unlock() }
        if let value = current, value.id == id { current = nil; value.fence.invalidate() }
    }
    func clear(id: Int) {
        lock.lock(); defer { lock.unlock() }
        if let value = current, value.id == id { current = nil; value.fence.invalidate() }
    }
    func invalidateAll() {
        lock.lock(); defer { lock.unlock() }
        current?.fence.invalidate(); current = nil
    }
}

private final class MCPLegacySSEStartup: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    func markEndpoint() { lock.lock(); seen = true; lock.unlock() }
    func hasEndpoint() -> Bool { lock.lock(); defer { lock.unlock() }; return seen }
}

/// The 2024 HTTP+SSE transport has one server stream and a separate POST URL.
/// Requests are serialized because server messages do not identify their owner.
actor MCPLegacySSETransport: MCPGuardedTransport, MCPTransportHealthChecking, MCPTransportRetirementObserving {
    private enum Event: Sendable { case endpoint(Data), request(MCPServerRequest, MCPReplyFence), message(Data) }
    private struct Pending {
        let originalID: Int
        let wireID: Int
        let response: MCPInteractionDeadline<MCPRPCResponse>
        let method: String
        let completionFence: MCPReplyFence
        var acceptedTemplate: URLRequest?
        var received = false
    }
    private let endpoint: URL
    private let headerReferences: [String: String]
    private let resolver: MCPSecretResolver
    private let authorizationResolver: MCPAuthorizationResolver?
    private let authorizationRefresher: MCPAuthorizationRefresher?
    private let loader: any MCPLegacySSEDataLoading
    private let requestGate = MCPConfigurationMutationGate()
    private let fence = MCPReplyFence()
    private var contentChanges: MCPContentChangeFeed?
    private var streamTask: Task<Void, Never>?
    private var endpointReady: MCPInteractionDeadline<URL>?
    private var postEndpoint: URL?
    private var pending: Pending?
    private var nextWireID = 1
    private var retiredWireIDs = Set<Int>()
    private var activeOwner: UUID?
    private let serverRequests = MCPLegacySSEServerRequests()
    private let clientResponses = MCPLegacySSEClientResponses()
    private var cancellationAttempt: (owner: UUID, task: Task<Void, Never>)?
    private var closingError: MCPError?
    private var closed = false
    private var terminalError: MCPError?

    func setContentChangeFeed(_ feed: MCPContentChangeFeed) { contentChanges = feed }

    init(endpoint: URL, headerReferences: [String: String], resolver: @escaping MCPSecretResolver,
         authorizationResolver: MCPAuthorizationResolver?, authorizationRefresher: MCPAuthorizationRefresher?,
         loader: any MCPLegacySSEDataLoading) throws {
        _ = try MCPServerConfig(identifier: "legacy-sse", displayName: "Legacy SSE",
            transport: .legacySSE(url: endpoint, headerReferences: headerReferences))
        self.endpoint = endpoint; self.headerReferences = headerReferences
        self.resolver = resolver; self.authorizationResolver = authorizationResolver
        self.authorizationRefresher = authorizationRefresher; self.loader = loader
    }

    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }

    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        guard serverRequestHandler == nil else {
            throw MCPError.capabilityUnavailable("Interactive requests are not supported by the 2024 SSE transport.")
        }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let owner = UUID(), deadline = MCPInteractionDeadline<MCPRPCResponse>()
        do {
            return try await withTaskCancellationHandler {
                try await deadline.run(seconds: seconds) { [self] in
                    try await requestGate.run { [self] in
                        try await performRequest(request, owner: owner, seconds: seconds, authority: authority)
                    }
                }
            } onCancel: { Task { await self.cancelActive(owner, error: .cancelled) } }
        } catch {
            if error is CancellationError { await cancelActive(owner, error: .cancelled); throw MCPError.cancelled }
            if error as? MCPError == .timeout { await cancelActive(owner, error: .timeout) }
            throw error
        }
    }

    private func performRequest(_ request: MCPRPCRequest, owner: UUID, seconds: TimeInterval,
                                authority: MCPReplyAuthority) async throws -> MCPRPCResponse {
        try Task.checkCancellation(); try requireOpen()
        let effective = authority.adding(fence)
        try effective.commit {}
        activeOwner = owner
        defer {
            if activeOwner == owner {
                activeOwner = nil
                if let pending { clientResponses.clear(id: pending.wireID) }
                pending = nil
            }
        }
        var messageStarted = false
        do {
            let destination = try await startIfNeeded(authority: effective, seconds: seconds)
            try Task.checkCancellation(); try effective.commit {}
            var attempt = 0
            while true {
                guard pending == nil, nextWireID < Int.max else { throw MCPError.outputLimitExceeded }
                let wireID = nextWireID; nextWireID += 1
                let response = MCPInteractionDeadline<MCPRPCResponse>()
                let completionFence = MCPReplyFence()
                clientResponses.install(id: wireID, fence: completionFence)
                pending = .init(originalID: request.id, wireID: wireID, response: response,
                                method: request.method, completionFence: completionFence)
                let outgoing = MCPRPCRequest(id: wireID, method: request.method, params: request.params)
                messageStarted = true
                let outcome: PostOutcome
                do {
                    outcome = try await post(try encodeLine(outgoing), to: destination, authority: effective,
                                                 seconds: seconds, mayRefresh: attempt == 0, permitsReadRetry: true)
                } catch {
                    if !closed { terminate((error as? MCPError) ?? .unavailable("Legacy SSE request failed; its remote outcome may be unknown.")) }
                    throw error
                }
                switch outcome {
                case .retry:
                    guard retiredWireIDs.count < 256 else { throw MCPError.outputLimitExceeded }
                    retiredWireIDs.insert(wireID); clientResponses.clear(id: wireID); pending = nil; response.cancel()
                    attempt += 1
                    continue
                case .accepted(let template):
                    guard var current = pending, current.wireID == wireID else { throw MCPError.cancelled }
                    current.acceptedTemplate = template; pending = current
                }
                try Task.checkCancellation(); try effective.commit {}
                let value = try await response.run(seconds: seconds) {
                    try await Task.sleep(for: .seconds(31_536_000)); throw MCPError.timeout
                }
                try Task.checkCancellation(); try effective.commit {}
                return value
            }
        } catch {
            if messageStarted || error is CancellationError || error as? MCPError == .timeout {
                await cancelActive(owner, error: error as? MCPError == .timeout ? .timeout : .cancelled)
            }
            throw error
        }
    }

    func notify(_ notification: MCPRPCNotification) async throws {
        try requireOpen()
        guard let destination = postEndpoint else { throw MCPError.unavailable("Legacy SSE stream is not connected.") }
        _ = try await post(try encodeLine(notification), to: destination, authority: MCPReplyAuthority().adding(fence), seconds: 30)
    }

    func close() async { terminate(.cancelled) }
    func checkHealth() async throws { try requireOpen(); try MCPReplyAuthority().adding(fence).commit {} }
    func retirementFence() async -> MCPReplyFence? { fence }

    private func startIfNeeded(authority: MCPReplyAuthority, seconds: TimeInterval) async throws -> URL {
        if let postEndpoint { return postEndpoint }
        try requireOpen()
        guard streamTask == nil else { throw MCPError.unavailable("Legacy SSE connection is already starting.") }
        var request = URLRequest(url: endpoint, timeoutInterval: max(0.1, seconds))
        request.httpMethod = "GET"
        try await addHeaders(to: &request, authority: authority)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let ready = MCPInteractionDeadline<URL>()
        endpointReady = ready
        let (events, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let loader = self.loader, fence = self.fence, streamRequest = request, serverRequests = self.serverRequests
        let clientResponses = self.clientResponses
        let changes = contentChanges
        let startup = MCPLegacySSEStartup()
        let endpoint = self.endpoint, refresher = authorizationRefresher
        let authorizationReference = headerReferences.first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?.value
        streamTask = Task { [weak self] in
            let load = Task {
                defer { fence.invalidate(); continuation.finish() }
                let onEvent: @Sendable (Data?, String?, String) throws -> Void = { data, _, type in
                        guard let data else {
                            if type == "endpoint" { fence.invalidate(); throw MCPError.malformedMessage("Empty legacy SSE endpoint") }
                            return
                        }
                        let event: Event
                        switch type {
                        case "endpoint": startup.markEndpoint(); event = .endpoint(data)
                        case "message":
                            do {
                                if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                                   object["jsonrpc"] as? String == "2.0", object["id"] == nil,
                                   object["result"] == nil, object["error"] == nil,
                                   object["method"] as? String == "notifications/cancelled" {
                                    if let cancelled = try? JSONDecoder().decode(MCPLegacySSEServerCancellation.self, from: data) {
                                        serverRequests.cancel(cancelled.params.requestId)
                                    }
                                    return
                                }
                                if let incoming = try MCPHTTPTransport.serverRequest(in: data) {
                                    event = .request(incoming, try serverRequests.register(incoming.id))
                                } else {
                                    _ = try MCPHTTPTransport.isSSENotification(data, changes: changes)
                                    clientResponses.observe(data)
                                    event = .message(data)
                                }
                            } catch { fence.invalidate(); throw error }
                        default: return
                        }
                        switch continuation.yield(event) {
                        case .enqueued: break
                        case .dropped, .terminated: fence.invalidate(); throw MCPError.outputLimitExceeded
                        @unknown default: fence.invalidate(); throw MCPError.outputLimitExceeded
                        }
                }
                var current = streamRequest
                var refreshed = false
                while true {
                    do {
                        _ = try await loader.loadLegacyEvents(current, authority: authority, onEvent: onEvent)
                        return MCPError.unavailable("Legacy SSE stream ended.")
                    } catch let challenge as MCPHTTPStandaloneUnauthorized {
                        guard challenge.endpoint == endpoint, challenge.source == .stream, !startup.hasEndpoint(),
                              !refreshed, let reference = authorizationReference,
                              let rejected = current.value(forHTTPHeaderField: "Authorization"), let refresher else {
                            return challenge.endpoint == endpoint && challenge.source == .stream ? MCPError.http(status: 401) : MCPError.unsafeRedirect
                        }
                        do {
                            try Task.checkCancellation(); try authority.commit {}
                            guard let replacement = try await refresher(reference, endpoint, rejected) else { return MCPError.http(status: 401) }
                            try Task.checkCancellation(); try authority.commit {}
                            current.setValue(try MCPHTTPTransport.safeHeaderValue(replacement), forHTTPHeaderField: "Authorization")
                            refreshed = true
                        } catch { return (error as? MCPError) ?? .cancelled }
                    } catch {
                        return (error as? MCPError) ?? .unavailable("Legacy SSE stream failed.")
                    }
                }
            }
            defer { load.cancel(); continuation.finish() }
            for await event in events {
                guard !Task.isCancelled, let self else { return }
                await self.receive(event)
            }
            let failure = await load.value
            await self?.streamEnded(failure)
        }
        return try await ready.run(seconds: seconds) {
            try await Task.sleep(for: .seconds(31_536_000)); throw MCPError.timeout
        }
    }

    private func receive(_ event: Event) {
        guard !closed else { return }
        do {
            switch event {
            case .endpoint(let data):
                guard postEndpoint == nil, let raw = String(data: data, encoding: .utf8), !raw.isEmpty,
                      raw.utf8.count <= 8_192, let url = URL(string: raw, relativeTo: endpoint)?.absoluteURL,
                      MCPServerConfig.isSecureEndpoint(url), MCPHTTPTransport.sameOrigin(endpoint, url) else {
                    throw MCPError.unsafeRedirect
                }
                postEndpoint = url; endpointReady?.succeedCancellingWork(url); endpointReady = nil
            case .request(let incoming, let requestFence):
                guard postEndpoint != nil else { throw MCPError.malformedMessage("Request before legacy SSE endpoint") }
                try handleServerRequest(incoming, fence: requestFence)
            case .message(let data):
                guard postEndpoint != nil else { throw MCPError.malformedMessage("Message before legacy SSE endpoint") }
                if try !MCPHTTPTransport.isSSENotification(data) {
                    let reply: MCPRPCResponse
                    do { reply = try JSONDecoder().decode(MCPRPCResponse.self, from: data) }
                    catch { throw MCPError.malformedMessage("Invalid legacy SSE response") }
                    if let id = reply.id, retiredWireIDs.contains(id) { return }
                    guard var pending, !pending.received, reply.jsonrpc == "2.0", reply.id == pending.wireID,
                          (reply.result == nil) != (reply.error == nil) else { throw MCPError.mismatchedResponse }
                    pending.received = true; self.pending = pending
                    pending.response.succeedCancellingWork(.init(jsonrpc: reply.jsonrpc, id: pending.originalID,
                                                                 result: reply.result, error: reply.error))
                }
            }
        } catch let error as MCPError { terminate(error) }
        catch { terminate(.malformedMessage("Invalid legacy SSE event")) }
    }

    private func handleServerRequest(_ incoming: MCPServerRequest, fence requestFence: MCPReplyFence) throws {
        guard let destination = postEndpoint else { throw MCPError.cancelled }
        do { try MCPReplyAuthority().adding(requestFence).commit {} }
        catch { return } // A cancellation already arrived on the stream.
        let reply: MCPServerReply
        if incoming.method == "ping" {
            reply = incoming.params == nil || incoming.params?.objectValue != nil
                ? .result(.object([:])) : .error(.init(code: -32602, message: "Invalid ping parameters."))
        } else { reply = .error(.init(code: -32601, message: "Unsupported server request.")) }
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.post(try encodeLine(MCPServerResponse(id: incoming.id, reply: reply)), to: destination,
                                    authority: MCPReplyAuthority().adding(self.fence).adding(requestFence), seconds: 30)
                await self.completeServerRequest(incoming.id, fence: requestFence)
            } catch { await self.serverReplyFailed(incoming.id, fence: requestFence, error: error) }
        }
    }

    private func completeServerRequest(_ id: MCPServerRequestID, fence: MCPReplyFence) {
        _ = serverRequests.finish(id, fence: fence)
    }
    private func serverReplyFailed(_ id: MCPServerRequestID, fence: MCPReplyFence, error: Error) {
        guard serverRequests.finish(id, fence: fence) else { return }
        terminate((error as? MCPError) ?? .unavailable("Legacy SSE reply failed."))
    }

    private enum PostOutcome { case accepted(URLRequest), retry }
    private func post(_ data: Data, to destination: URL, authority: MCPReplyAuthority, seconds: TimeInterval,
                      mayRefresh: Bool = true, permitsReadRetry: Bool = false) async throws -> PostOutcome {
        try requireOpen(); try authority.commit {}
        var request = URLRequest(url: destination, timeoutInterval: max(0.1, seconds))
        request.httpMethod = "POST"; request.httpBody = data
        try await addHeaders(to: &request, authority: authority)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try await loader.loadServerReply(request, authority: authority)
        try requireOpen(); try authority.commit {}
        guard result.response.url == destination else { throw MCPError.unsafeRedirect }
        guard result.data.count <= MCPHTTPTransport.maximumResponseBytes else { throw MCPError.outputLimitExceeded }
        if result.response.statusCode == 401, mayRefresh, let refresher = authorizationRefresher,
           let reference = headerReferences.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame })?.value,
           let rejected = request.value(forHTTPHeaderField: "Authorization"),
           let replacement = try await refresher(reference, endpoint, rejected) {
            try requireOpen(); try authority.commit {}
            let method = (try? JSONDecoder().decode(MCPJSONValue.self, from: data))?.objectValue?["method"]?.stringValue
            guard permitsReadRetry, let method, ["initialize", "tools/list", "resources/list", "resources/templates/list", "resources/read", "prompts/list", "prompts/get", "completion/complete"].contains(method) else {
                throw MCPError.unavailable("MCP authorization was refreshed after a rejected request. Check the remote outcome before retrying.")
            }
            _ = try MCPHTTPTransport.safeHeaderValue(replacement)
            return .retry
        }
        guard (200..<300).contains(result.response.statusCode) else { throw MCPError.http(status: result.response.statusCode) }
        guard result.data.count <= MCPHTTPTransport.maximumResponseBytes else { throw MCPError.outputLimitExceeded }
        request.httpBody = nil
        return .accepted(request)
    }

    private func addHeaders(to request: inout URLRequest, authority: MCPReplyAuthority) async throws {
        for (name, reference) in headerReferences {
            let value: String
            if name.caseInsensitiveCompare("Authorization") == .orderedSame, let authorizationResolver {
                value = try await authorizationResolver(reference, endpoint)
            } else { value = try await resolver(reference) }
            try requireOpen(); try authority.commit {}
            request.setValue(try MCPHTTPTransport.safeHeaderValue(value), forHTTPHeaderField: name)
        }
    }

    private func requireOpen() throws {
        guard !closed, closingError == nil else { throw terminalError ?? closingError ?? .cancelled }
        try Task.checkCancellation()
    }
    private func cancelActive(_ owner: UUID, error: MCPError) async {
        if let attempt = cancellationAttempt, attempt.owner == owner {
            await attempt.task.value
            terminate(error)
            return
        }
        guard activeOwner == owner, !closed, closingError == nil else { return }
        guard let pending, pending.method != "initialize", !pending.received,
              var request = pending.acceptedTemplate else { terminate(error); return }
        let authority = MCPReplyAuthority().adding(fence).adding(pending.completionFence)
        do {
            try authority.commit {}
            request.httpBody = try encodeLine(MCPLegacySSEClientCancellation(params: .init(requestId: pending.wireID)))
        } catch { terminate(.cancelled); return }
        let controlRequest = request, loader = self.loader
        closingError = error
        let task = Task.detached {
            let deadline = MCPInteractionDeadline<Void>()
            do {
                try await deadline.run(seconds: 1) {
                    let result = try await loader.loadServerReply(controlRequest, authority: authority)
                    guard result.response.url == controlRequest.url,
                          result.data.count <= MCPHTTPTransport.maximumResponseBytes,
                          (200..<300).contains(result.response.statusCode) else { throw MCPError.cancelled }
                }
            } catch { /* Cancellation is a bounded, best-effort notification. */ }
        }
        cancellationAttempt = (owner, task)
        await task.value
        if cancellationAttempt?.owner == owner { cancellationAttempt = nil }
        terminate(error)
    }
    private func streamEnded(_ error: MCPError) { if !closed { terminate(error) } }
    private func terminate(_ error: MCPError) {
        guard !closed else { return }
        closed = true; terminalError = error; fence.invalidate()
        cancellationAttempt?.task.cancel(); cancellationAttempt = nil; closingError = nil
        endpointReady?.cancel(error: error); endpointReady = nil
        pending?.response.cancel(error: error); pending = nil
        clientResponses.invalidateAll(); serverRequests.invalidateAll()
        streamTask?.cancel(); streamTask = nil; postEndpoint = nil
    }
}
