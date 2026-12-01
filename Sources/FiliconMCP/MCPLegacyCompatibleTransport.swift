import Foundation

private final class MCPLegacyAuthorizationOverride: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (rejected: String, replacement: String)?
    func resolve(_ current: String) -> String {
        lock.lock(); defer { lock.unlock() }
        guard let value else { return current }
        if current == value.rejected { return value.replacement }
        self.value = nil
        return current
    }
    func update(rejected: String, replacement: String) {
        lock.lock(); value = (rejected, replacement); lock.unlock()
    }
}

/// Preserve existing 2025 Streamable HTTP configurations while falling back
/// to the older GET + separate POST transport when initialization is rejected.
actor MCPLegacyCompatibleTransport: MCPInteractiveTransport, MCPGuardedTransport, MCPTransportHealthChecking, MCPTransportRetirementObserving, MCPTransportContentChangeTracking, MCPTransportLegacyEventMonitoring {
    private enum Selection { case streamable, sse }
    private let streamable: MCPHTTPTransport
    private let sse: MCPLegacySSETransport
    private let negotiation = MCPConfigurationMutationGate()
    private var selection: Selection?
    private var closed = false

    func setContentChangeFeed(_ feed: MCPContentChangeFeed) async {
        await streamable.setContentChangeFeed(feed)
        await sse.setContentChangeFeed(feed)
    }

    init(endpoint: URL, headerReferences: [String: String], resolver: @escaping MCPSecretResolver,
         authorizationResolver: MCPAuthorizationResolver?, authorizationRefresher: MCPAuthorizationRefresher?,
         loader: any MCPLegacySSEDataLoading) throws {
        let override = MCPLegacyAuthorizationOverride()
        let resolvedAuthorization: MCPAuthorizationResolver = { reference, endpoint in
            let current: String
            if let authorizationResolver { current = try await authorizationResolver(reference, endpoint) }
            else { current = try await resolver(reference) }
            return override.resolve(current)
        }
        let refresh: MCPAuthorizationRefresher?
        if let authorizationRefresher {
            refresh = { reference, endpoint, rejected in
                let replacement = try await authorizationRefresher(reference, endpoint, rejected)
                if let replacement { override.update(rejected: rejected, replacement: replacement) }
                return replacement
            }
        } else { refresh = nil }
        streamable = try MCPHTTPTransport(endpoint: endpoint, headerReferences: headerReferences,
            secretResolver: resolver, loader: loader, authorizationResolver: resolvedAuthorization,
            authorizationRefresher: refresh)
        sse = try MCPLegacySSETransport(endpoint: endpoint, headerReferences: headerReferences,
            resolver: resolver, authorizationResolver: resolvedAuthorization, authorizationRefresher: refresh, loader: loader)
    }

    func request(_ request: MCPRPCRequest, timeout: Duration) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: nil)
    }

    func request(_ request: MCPRPCRequest, timeout: Duration,
                 serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await self.request(request, timeout: timeout, authority: .init(), serverRequestHandler: serverRequestHandler)
    }

    func request(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                 serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        guard !closed else { throw MCPError.cancelled }
        if let selection { return try await selectedRequest(selection, request: request, timeout: timeout,
                                                             authority: authority, handler: serverRequestHandler) }
        guard request.method == "initialize" || request.method == "server/discover" else {
            throw MCPError.unavailable("MCP transport has not initialized.")
        }
        return try await negotiation.run { [self] in
            try await negotiate(request, timeout: timeout, authority: authority, handler: serverRequestHandler)
        }
    }

    private func negotiate(_ request: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                           handler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        if let selection { return try await selectedRequest(selection, request: request, timeout: timeout,
                                                             authority: authority, handler: handler) }
        if request.method == "server/discover" {
            let response = try await streamable.request(request, timeout: timeout, authority: authority, serverRequestHandler: handler)
            try Task.checkCancellation(); guard !closed else { throw MCPError.cancelled }
            // A legacy HTTP+SSE endpoint may answer an unknown modern method
            // before rejecting Streamable HTTP initialization. Keep selection
            // open until the subsequent initialize request identifies it.
            if response.error?.code != -32601 { selection = .streamable }
            return response
        }
        do {
            let response = try await streamable.request(request, timeout: timeout, authority: authority, serverRequestHandler: handler)
            try Task.checkCancellation(); guard !closed else { throw MCPError.cancelled }
            selection = .streamable
            return response
        } catch let error as MCPError {
            guard !closed, !Task.isCancelled else { throw MCPError.cancelled }
            guard [.http(status: 400), .http(status: 404), .http(status: 405)].contains(error) else { throw error }
            try authority.commit {}
            let response = try await sse.request(Self.legacyRequest(request), timeout: timeout, authority: authority, serverRequestHandler: nil)
            try Task.checkCancellation(); guard !closed else { throw MCPError.cancelled }
            selection = .sse
            await streamable.close()
            return response
        }
    }

    private func selectedRequest(_ selected: Selection, request: MCPRPCRequest, timeout: Duration,
                                 authority: MCPReplyAuthority, handler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        switch selected {
        case .streamable: try await streamable.request(request, timeout: timeout, authority: authority, serverRequestHandler: handler)
        case .sse: try await sse.request(Self.legacyRequest(request), timeout: timeout, authority: authority, serverRequestHandler: handler)
        }
    }

    private static func legacyRequest(_ request: MCPRPCRequest) -> MCPRPCRequest {
        guard request.method == "initialize" else { return request }
        var params = request.params?.objectValue ?? [:]
        params["protocolVersion"] = .string(MCPProtocol.httpSSELegacy)
        params["capabilities"] = .object([:])
        return MCPRPCRequest(id: request.id, method: request.method, params: .object(params))
    }

    func notify(_ notification: MCPRPCNotification) async throws {
        guard !closed, let selection else { throw MCPError.cancelled }
        switch selection {
        case .streamable: try await streamable.notify(notification)
        case .sse: try await sse.notify(notification)
        }
    }
    func usesOldSSE() -> Bool { selection == .sse }
    func startModernToolsSubscription(_ rpc: MCPRPCRequest) async throws {
        guard !closed, selection == .streamable else { throw MCPError.cancelled }
        try await streamable.startModernToolsSubscription(rpc)
    }
    func startModernResourceSubscription(_ rpc: MCPRPCRequest, uri: String, authority: MCPReplyAuthority) async throws -> Bool {
        guard !closed, selection == .streamable else { throw MCPError.cancelled }
        return try await streamable.startModernResourceSubscription(rpc, uri: uri, authority: authority)
    }
    func cancelModernResourceSubscription(_ id: Int) async {
        guard selection == .streamable else { return }
        await streamable.cancelModernResourceSubscription(id)
    }
    func modernListMonitoringAvailable(_ flag: String) async -> Bool {
        guard !closed, selection == .streamable else { return false }
        return await streamable.modernListMonitoringAvailable(flag)
    }
    func makeLiveResourceWatch(uri: String, feed: MCPContentChangeFeed) async throws -> MCPResourceChangeWatch? {
        guard !closed, let selection else { return nil }
        switch selection {
        case .streamable: return try await streamable.makeLiveResourceWatch(uri: uri, feed: feed)
        case .sse:
            try await sse.checkHealth()
            return try feed.watchResource(uri: uri)
        }
    }
    func legacyEventStreamAvailable() async -> Bool {
        guard !closed, let selection else { return false }
        switch selection {
        case .streamable: return await streamable.legacyEventStreamAvailable()
        case .sse: return (try? await sse.checkHealth()) != nil
        }
    }
    func checkHealth() async throws {
        guard !closed, let selection else { throw MCPError.cancelled }
        switch selection {
        case .streamable: try await streamable.checkHealth()
        case .sse: try await sse.checkHealth()
        }
    }
    func retirementFence() async -> MCPReplyFence? {
        guard !closed, let selection else { return nil }
        switch selection {
        case .streamable: return await streamable.retirementFence()
        case .sse: return await sse.retirementFence()
        }
    }
    func close() async {
        closed = true
        await streamable.close(); await sse.close()
    }
}
