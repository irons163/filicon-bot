import Foundation

public typealias MCPAuthorizationResolver = @Sendable (_ reference: String, _ resourceEndpoint: URL) async throws -> String
public typealias MCPAuthorizationRefresher = @Sendable (_ reference: String, _ resourceEndpoint: URL, _ rejectedValue: String) async throws -> String?

public struct MCPHTTPResponse: @unchecked Sendable {
    public let data: Data
    public let response: HTTPURLResponse
    public init(data: Data, response: HTTPURLResponse) { self.data = data; self.response = response }
}

public protocol MCPHTTPDataLoading: Sendable {
    func load(_ request: URLRequest) async throws -> MCPHTTPResponse
}

public protocol MCPHTTPEventDataLoading: MCPHTTPDataLoading {
    /// Deliver each SSE data event while receiving it, and abort the load if
    /// the callback throws. The returned response still contains the full body.
    func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse
    /// Start the request inside `authority.commit`, with no asynchronous gap
    /// between the check and the network task's start; never follow redirects.
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse
}

protocol MCPLegacySSEDataLoading: MCPHTTPEventDataLoading {
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse
}

/// Initialization streams can assign a session before sending server pings.
/// Headers must be origin-validated and delivered before any event callback.
public protocol MCPHTTPInitializationEventLoading: MCPHTTPEventDataLoading {
    func loadInitialization(_ request: URLRequest, authority: MCPReplyAuthority,
                            onEvent: @escaping @Sendable (Data) throws -> Void,
                            onResponseHeaders: @escaping @Sendable (HTTPURLResponse) -> Void) async throws -> MCPHTTPResponse
}

/// Guarded loaders must commit authority at the first actual I/O handoff.
public protocol MCPHTTPGuardedDataLoading: MCPHTTPEventDataLoading {
    func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                     onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse
}

/// Session-aware loaders report a 404 at response headers, before a slow or
/// unbounded body can delay revocation of concurrent session operations.
public protocol MCPHTTPSessionAwareDataLoading: MCPHTTPGuardedDataLoading {
    func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                          onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                          onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
}

public protocol MCPHTTPStandaloneEventLoading: MCPHTTPSessionAwareDataLoading {
    /// A loader may throw `MCPHTTPStandaloneUnauthorized` only after verifying
    /// that the 401 came from the exact requested resource endpoint.
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
    /// Report an accepted, origin-checked SSE response as soon as its headers arrive.
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
    /// Report stream loss before returning control to asynchronous consumers.
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onDisconnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
}

/// Opt in only when connection and loss callbacks are delivered at the
/// verified transport boundary, before later asynchronous handoffs can run.
public protocol MCPHTTPStandaloneLifecycleReporting: MCPHTTPStandaloneEventLoading {}

/// A modern subscription loader must validate the exact origin and commit
/// authority at the POST handoff, delivering each bounded SSE event in order.
public protocol MCPHTTPModernSubscriptionLoading: MCPHTTPDataLoading {
    func loadModernSubscription(_ request: URLRequest, authority: MCPReplyAuthority,
                                onEvent: @escaping @Sendable (Data?, String?) throws -> Void) async throws -> MCPHTTPResponse
}

public extension MCPHTTPStandaloneEventLoading {
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        let response = try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent,
                                                       onRetry: onRetry, onSessionExpired: onSessionExpired)
        if let url = response.response.url, url == request.url, (200..<300).contains(response.response.statusCode),
           response.response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
            onConnected()
        }
        return response
    }
    func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onDisconnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        defer { onDisconnected() }
        return try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent,
            onRetry: onRetry, onConnected: onConnected, onSessionExpired: onSessionExpired)
    }
}

public struct MCPHTTPStandaloneUnauthorized: Error, Sendable {
    public enum Source: Sendable, Equatable { case stream, serverReply }
    public let endpoint: URL
    public let source: Source
    public init(endpoint: URL, source: Source = .stream) { self.endpoint = endpoint; self.source = source }
}

public protocol MCPHTTPResumableDataLoading: MCPHTTPSessionAwareDataLoading {
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onAuthorizationUpdated: @escaping @Sendable (String) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse
}

public extension MCPHTTPResumableDataLoading {
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadResumable(request, authority: authority, onEvent: onEvent, onSessionExpired: onSessionExpired)
    }
    func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onAuthorizationUpdated: @escaping @Sendable (String) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadResumable(request, authority: authority, onEvent: onEvent,
            onAuthorizationRejected: { rejected in
                let replacement = try await onAuthorizationRejected(rejected)
                if let replacement { onAuthorizationUpdated(replacement) }
                return replacement
            }, onSessionExpired: onSessionExpired)
    }
}

public extension MCPHTTPEventDataLoading {
    func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        throw MCPError.capabilityUnavailable("The configured HTTP loader cannot safely send server replies.")
    }
    func loadServerReply(_ request: URLRequest) async throws -> MCPHTTPResponse {
        try await loadServerReply(request, authority: .init())
    }
}

private final class SecureSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowRedirects: Bool
    init(allowRedirects: Bool) { self.allowRedirects = allowRedirects }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard allowRedirects, let from = task.currentRequest?.url, let to = request.url,
              MCPHTTPTransport.sameOrigin(from, to),
              !(from.scheme?.lowercased() == "https" && to.scheme?.lowercased() != "https") else {
            completionHandler(nil); return
        }
        completionHandler(request)
    }
}

public final class MCPSecureURLSessionLoader: MCPHTTPStandaloneLifecycleReporting, MCPHTTPResumableDataLoading, MCPHTTPModernSubscriptionLoading, MCPHTTPInitializationEventLoading, MCPLegacySSEDataLoading, @unchecked Sendable {
    private let session: URLSession
    private let allowRedirects: Bool
    public init(configuration: URLSessionConfiguration? = nil, allowRedirects: Bool = true) {
        let configuration = configuration ?? URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        self.allowRedirects = allowRedirects
        session = URLSession(configuration: configuration, delegate: SecureSessionDelegate(allowRedirects: allowRedirects), delegateQueue: nil)
    }
    public func load(_ request: URLRequest) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: nil, permitRedirects: true, authority: nil)
    }
    public func load(_ request: URLRequest, onEvent: @escaping @Sendable (Data) throws -> Void) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: Optional(onEvent), permitRedirects: true, authority: nil)
    }
    public func loadInitialization(_ request: URLRequest, authority: MCPReplyAuthority,
                                   onEvent: @escaping @Sendable (Data) throws -> Void,
                                   onResponseHeaders: @escaping @Sendable (HTTPURLResponse) -> Void) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: onEvent, permitRedirects: true, authority: authority,
                       onResponseHeaders: onResponseHeaders)
    }
    public func loadServerReply(_ request: URLRequest, authority: MCPReplyAuthority) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: nil, permitRedirects: false, authority: authority)
    }
    func loadLegacyEvents(_ request: URLRequest, authority: MCPReplyAuthority,
                          onEvent: @escaping @Sendable (Data?, String?, String) throws -> Void) async throws -> MCPHTTPResponse {
        guard let endpoint = request.url, MCPServerConfig.isSecureEndpoint(endpoint),
              request.httpMethod?.uppercased() == "GET" else { throw MCPError.insecureEndpoint }
        let transfer = MCPBoundedHTTPTransfer(endpoint: endpoint, maximumBytes: MCPHTTPTransport.maximumResponseBytes,
            timeout: request.timeoutInterval, allowRedirects: false, method: "GET", authority: authority,
            onTypedStreamEvent: onEvent)
        return try await transfer.perform(request, in: session)
    }
    public func loadGuarded(_ request: URLRequest, authority: MCPReplyAuthority,
                            onEvent: (@Sendable (Data) throws -> Void)?) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: onEvent, permitRedirects: true, authority: authority)
    }
    public func loadSessionAware(_ request: URLRequest, authority: MCPReplyAuthority?,
                                 onEvent: (@Sendable (Data) throws -> Void)?, serverReply: Bool,
                                 onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await load(request, onEvent: onEvent, permitRedirects: !serverReply, authority: authority,
                       onSessionExpired: onSessionExpired)
    }
    public func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent, onRetry: onRetry,
                                       onConnected: {}, onSessionExpired: onSessionExpired)
    }
    public func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadStandaloneEvents(request, authority: authority, onEvent: onEvent, onRetry: onRetry,
                                       onConnected: onConnected, onDisconnected: {}, onSessionExpired: onSessionExpired)
    }
    public func loadStandaloneEvents(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data?, String?) throws -> Void,
        onRetry: @escaping @Sendable (UInt64) -> Void, onConnected: @escaping @Sendable () -> Void,
        onDisconnected: @escaping @Sendable () -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        guard let endpoint = request.url, MCPServerConfig.isSecureEndpoint(endpoint),
              request.httpMethod?.uppercased() == "GET" else { throw MCPError.insecureEndpoint }
        let transfer = MCPBoundedHTTPTransfer(endpoint: endpoint, maximumBytes: MCPHTTPTransport.maximumResponseBytes,
            timeout: request.timeoutInterval, allowRedirects: false, method: "GET", authority: authority,
            onSessionExpired: request.value(forHTTPHeaderField: "MCP-Session-Id") == nil ? nil : onSessionExpired,
            onStreamEvent: onEvent, onStreamRetry: onRetry, onStreamConnected: onConnected, onStreamEnded: onDisconnected)
        return try await transfer.perform(request, in: session)
    }

    public func loadModernSubscription(_ request: URLRequest, authority: MCPReplyAuthority,
                                       onEvent: @escaping @Sendable (Data?, String?) throws -> Void) async throws -> MCPHTTPResponse {
        guard let endpoint = request.url, MCPServerConfig.isSecureEndpoint(endpoint),
              request.httpMethod?.uppercased() == "POST",
              request.value(forHTTPHeaderField: "Mcp-Method") == "subscriptions/listen" else { throw MCPError.insecureEndpoint }
        let transfer = MCPBoundedHTTPTransfer(endpoint: endpoint, maximumBytes: MCPHTTPTransport.maximumResponseBytes,
            timeout: request.timeoutInterval, allowRedirects: false, method: "POST", authority: authority, onStreamEvent: onEvent)
        return try await transfer.perform(request, in: session)
    }

    public func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadResumable(request, authority: authority, onEvent: onEvent,
                                 onAuthorizationRejected: { _ in nil }, onSessionExpired: onSessionExpired)
    }

    public func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        try await loadResumable(request, authority: authority, onEvent: onEvent,
                                onAuthorizationRejected: onAuthorizationRejected,
                                onAuthorizationUpdated: { _ in }, onSessionExpired: onSessionExpired)
    }

    public func loadResumable(_ request: URLRequest, authority: MCPReplyAuthority,
        onEvent: @escaping @Sendable (Data) throws -> Void,
        onAuthorizationRejected: @escaping @Sendable (String) async throws -> String?,
        onAuthorizationUpdated: @escaping @Sendable (String) -> Void,
        onSessionExpired: @escaping @Sendable () -> Void) async throws -> MCPHTTPResponse {
        guard let endpoint = request.url, MCPServerConfig.isSecureEndpoint(endpoint) else { throw MCPError.insecureEndpoint }
        let state = MCPResponseResumeState(), clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(request.timeoutInterval))
        var current = request
        var first = true
        var currentAuthorization = request.value(forHTTPHeaderField: "Authorization")
        var refreshedAfterUnauthorized = false
        while true {
            try Task.checkCancellation()
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { throw MCPError.timeout }
            let seconds = Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18
            current.timeoutInterval = max(0.001, seconds)
            let isInitial = first
            let transfer = MCPBoundedHTTPTransfer(endpoint: endpoint, maximumBytes: MCPHTTPTransport.maximumResponseBytes,
                timeout: seconds, allowRedirects: isInitial && allowRedirects && request.value(forHTTPHeaderField: "Authorization") == nil,
                method: current.httpMethod?.uppercased() ?? "POST", authority: authority,
                onSessionExpired: request.value(forHTTPHeaderField: "MCP-Session-Id") == nil ? nil : onSessionExpired,
                onResponseEvent: { data, id in
                    try state.record(data: data, id: id)
                    if let data { try onEvent(data) }
                }, onResponseRetry: { state.setRetry($0) }, responseIsComplete: { state.hasResponse() })
            let result: MCPHTTPResponse?
            do { result = try await transfer.perform(current, in: session) }
            catch {
                try Task.checkCancellation()
                let networkError = error as NSError
                guard networkError.domain == NSURLErrorDomain,
                      [URLError.networkConnectionLost.rawValue, URLError.notConnectedToInternet.rawValue,
                       URLError.timedOut.rawValue, URLError.cannotConnectToHost.rawValue].contains(networkError.code) else { throw error }
                if state.hasResponse(), let response = transfer.receivedResponse(),
                   (200..<300).contains(response.statusCode),
                   response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
                    return .init(data: state.body(), response: response)
                }
                if !isInitial, let response = transfer.receivedResponse(), (200..<300).contains(response.statusCode),
                   response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
                    refreshedAfterUnauthorized = false
                }
                guard state.cursor() != nil else { throw error }
                result = nil
            }
            if let result {
                let type = result.response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if isInitial && !type.contains("text/event-stream") { return result }
                if !isInitial, result.response.statusCode == 401, !refreshedAfterUnauthorized,
                   let rejected = current.value(forHTTPHeaderField: "Authorization") {
                    guard result.response.url == endpoint else { throw MCPError.unsafeRedirect }
                    let timeLeft = clock.now.duration(to: deadline)
                    guard timeLeft > .zero else { throw MCPError.timeout }
                    let secondsLeft = Double(timeLeft.components.seconds) + Double(timeLeft.components.attoseconds) / 1e18
                    refreshedAfterUnauthorized = true
                    let refresh = MCPInteractionDeadline<String?>()
                    guard let replacement = try await refresh.run(seconds: secondsLeft, operation: {
                        try await onAuthorizationRejected(rejected)
                    }) else { throw MCPError.http(status: 401) }
                    guard !replacement.isEmpty, replacement.utf8.count <= 8_192,
                          replacement.unicodeScalars.allSatisfy({ $0.value == 0x09 || ($0.value >= 0x20 && $0.value <= 0x7e) }) else {
                        throw MCPError.invalidConfiguration("Resolved MCP header value is invalid.")
                    }
                    try authority.commit {}
                    currentAuthorization = replacement
                    onAuthorizationUpdated(replacement)
                    current.setValue(replacement, forHTTPHeaderField: "Authorization")
                    continue
                }
                if !isInitial, result.response.statusCode == 401 { throw MCPError.http(status: 401) }
                guard (200..<300).contains(result.response.statusCode) else { return result }
                guard type.contains("text/event-stream") else { throw MCPError.invalidContentType(type) }
                refreshedAfterUnauthorized = false
                if state.hasResponse() {
                    return .init(data: state.body(), response: result.response)
                }
            }
            guard let id = state.cursor(), !id.isEmpty else {
                if let result { return result }
                throw MCPError.unavailable("MCP response stream disconnected without a resumption cursor. Check the remote outcome before retrying.")
            }
            guard id.utf8.count <= 8_192, id.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else {
                throw MCPError.malformedMessage("Invalid SSE event ID")
            }
            let wait = Duration.milliseconds(Int64(min(UInt64(Int64.max), max(100, state.retry()))))
            guard wait < clock.now.duration(to: deadline) else { throw MCPError.timeout }
            try await Task.sleep(for: wait)
            current = request
            current.httpMethod = "GET"; current.httpBody = nil
            current.setValue(nil, forHTTPHeaderField: "Content-Type")
            current.setValue(nil, forHTTPHeaderField: "Mcp-Method")
            current.setValue(nil, forHTTPHeaderField: "Mcp-Name")
            current.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            current.setValue(id, forHTTPHeaderField: "Last-Event-ID")
            current.setValue(currentAuthorization, forHTTPHeaderField: "Authorization")
            first = false
        }
    }
    private func load(_ request: URLRequest, onEvent: (@Sendable (Data) throws -> Void)?, permitRedirects: Bool,
                      authority: MCPReplyAuthority?, onSessionExpired: (@Sendable () -> Void)? = nil,
                      onResponseHeaders: (@Sendable (HTTPURLResponse) -> Void)? = nil) async throws -> MCPHTTPResponse {
        guard let endpoint = request.url, MCPServerConfig.isSecureEndpoint(endpoint) else { throw MCPError.insecureEndpoint }
        let transfer = MCPBoundedHTTPTransfer(endpoint: endpoint, maximumBytes: MCPHTTPTransport.maximumResponseBytes,
                                              timeout: request.timeoutInterval,
                                              allowRedirects: allowRedirects && permitRedirects && request.value(forHTTPHeaderField: "Authorization") == nil,
                                              method: request.httpMethod?.uppercased() ?? "GET", onEvent: onEvent, authority: authority,
                                              onSessionExpired: onSessionExpired, onResponseHeaders: onResponseHeaders)
        return try await transfer.perform(request, in: session)
    }
}

public actor MCPHTTPTransport: MCPInteractiveTransport, MCPGuardedTransport, MCPTransportHealthChecking, MCPTransportRetirementObserving, MCPTransportContentChangeTracking, MCPTransportLegacyEventMonitoring {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    private let endpoint: URL
    private let headerReferences: [String: String]
    private let resolver: MCPSecretResolver
    private let authorizationResolver: MCPAuthorizationResolver?
    private let authorizationRefresher: MCPAuthorizationRefresher?
    private let loader: any MCPHTTPDataLoading
    private let legacy: Bool
    private var sessionID: String?
    private var negotiatedVersion: String?
    private var closed = false
    private var terminalError: MCPError?
    private var generation: UInt64 = 0
    private var replyFence = MCPReplyFence()
    private var contentChanges: MCPContentChangeFeed?
    private var standaloneMonitoring = MCPStandaloneMonitoring()
    private var activeInteractions: [UUID: MCPInteractionDeadline<MCPInteractiveHTTPResponse>] = [:]
    private var standaloneEvents: Task<Void, Never>?
    private var modernSubscription: Task<Void, Never>?
    private var modernSubscriptionState: MCPModernToolsSubscription?
    private var modernSubscriptionReady: MCPInteractionDeadline<Void>?
    private var resourceSubscriptions: [Int: (task: Task<Void, Never>, ready: MCPInteractionDeadline<Void>)] = [:]

    var supportsModernNegotiation: Bool { !legacy }

    public func setContentChangeFeed(_ feed: MCPContentChangeFeed) {
        contentChanges = feed; standaloneMonitoring.setFeed(feed)
    }
    func makeLiveResourceWatch(uri: String, feed: MCPContentChangeFeed) throws -> MCPResourceChangeWatch? {
        guard !closed, negotiatedVersion == MCPProtocol.legacy else { return nil }
        return try standaloneMonitoring.makeWatch(uri: uri, feed: feed)
    }
    func legacyEventStreamAvailable() -> Bool { !closed && standaloneMonitoring.isAvailable() }

    public init(endpoint: URL, headerReferences: [String: String] = [:], legacy: Bool = false,
                secretResolver: @escaping MCPSecretResolver = { _ in throw MCPError.unavailable("Secret resolver is not configured.") },
                loader: (any MCPHTTPDataLoading)? = nil,
                authorizationResolver: MCPAuthorizationResolver? = nil,
                authorizationRefresher: MCPAuthorizationRefresher? = nil) throws {
        guard MCPServerConfig.isSecureEndpoint(endpoint) else { throw MCPError.insecureEndpoint }
        guard Set(headerReferences.keys.map { $0.lowercased() }).count == headerReferences.count else {
            throw MCPError.invalidConfiguration("Duplicate MCP HTTP header names.")
        }
        let reserved = Set(["mcp-method", "mcp-name", "mcp-protocol-version", "mcp-session-id"])
        guard !headerReferences.keys.contains(where: { reserved.contains($0.lowercased()) || $0.lowercased().hasPrefix("mcp-param-") }) else {
            throw MCPError.invalidConfiguration("MCP protocol headers are reserved.")
        }
        self.endpoint = endpoint; self.headerReferences = headerReferences; self.legacy = legacy
        self.resolver = secretResolver; self.loader = loader ?? MCPSecureURLSessionLoader(allowRedirects: headerReferences.isEmpty)
        self.authorizationResolver = authorizationResolver; self.authorizationRefresher = authorizationRefresher
    }

    public func request(_ rpc: MCPRPCRequest, timeout: Duration = .seconds(30)) async throws -> MCPRPCResponse {
        try await request(rpc, timeout: timeout, serverRequestHandler: nil)
    }

    /// Handles requests only for this RPC; shared connections never retain a
    /// conversation-specific callback. Callers must bind the handler to their
    /// own authorization and lifecycle before enabling client capabilities.
    public func request(_ rpc: MCPRPCRequest, timeout: Duration = .seconds(30),
                        serverRequestHandler: @escaping MCPServerRequestHandler) async throws -> MCPRPCResponse {
        try await request(rpc, timeout: timeout, serverRequestHandler: Optional(serverRequestHandler))
    }

    public func request(_ rpc: MCPRPCRequest, timeout: Duration, authority: MCPReplyAuthority,
                        serverRequestHandler: MCPServerRequestHandler?) async throws -> MCPRPCResponse {
        try await request(rpc, timeout: timeout, serverRequestHandler: serverRequestHandler, authority: authority)
    }

    private func request(_ rpc: MCPRPCRequest, timeout: Duration,
                         serverRequestHandler: MCPServerRequestHandler?, authority: MCPReplyAuthority? = nil) async throws -> MCPRPCResponse {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        if rpc.method == "initialize" {
            standaloneMonitoring.retire()
            standaloneMonitoring = MCPStandaloneMonitoring(feed: contentChanges)
            standaloneEvents?.cancel(); standaloneEvents = nil
            replyFence.invalidate(); replyFence = MCPReplyFence()
            generation &+= 1; cancelInteractions(); sessionID = nil; negotiatedVersion = nil
        }
        let expectedSession = sessionID, expectedGeneration = generation, expectedFence = replyFence
        do {
            return try await performRequest(rpc, timeout: timeout, serverRequestHandler: serverRequestHandler,
                authority: authority, expectedSession: expectedSession, expectedGeneration: expectedGeneration, expectedFence: expectedFence)
        }
        catch let error as MCPError where error == .http(status: 404) && expectedSession != nil {
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            retireExpiredSession()
            throw error
        }
        catch let error as MCPError where error == .toolCatalogChanged {
            guard !closed, generation == expectedGeneration, sessionID == expectedSession,
                  replyFence === expectedFence else { throw MCPError.cancelled }
            retireStandalone(error: error)
            throw error
        }
        catch {
            // Retiring an interaction also cancels its deadline. Preserve the
            // expiry as the connection failure instead of masking it as an
            // ordinary caller cancellation, which would retain a stale lease.
            if replyFence === expectedFence, terminalError == .http(status: 404) {
                throw MCPError.http(status: 404)
            }
            throw error
        }
    }

    private func performRequest(_ rpc: MCPRPCRequest, timeout: Duration,
                                serverRequestHandler: MCPServerRequestHandler?, authority: MCPReplyAuthority?,
                                expectedSession: String?, expectedGeneration: UInt64,
                                expectedFence: MCPReplyFence) async throws -> MCPRPCResponse {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = try encodeLine(rpc)
        request.timeoutInterval = max(0.1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if rpc.method != "initialize" { request.setValue(negotiatedVersion ?? (legacy ? MCPProtocol.legacy : MCPProtocol.current), forHTTPHeaderField: "MCP-Protocol-Version") }
        request.setValue(rpc.method, forHTTPHeaderField: "Mcp-Method")
        let name: String?
        switch rpc.method {
        case "resources/read":
            name = rpc.params?.objectValue?["uri"]?.stringValue
        case "tasks/get", "tasks/update", "tasks/cancel":
            // Task handles are bearer-sensitive. Route only to the configured
            // origin, using the same safe encoding and size limit as names.
            guard let taskID = rpc.params?.objectValue?["taskId"]?.stringValue, !taskID.isEmpty else {
                throw MCPError.malformedMessage("Missing task identifier")
            }
            name = taskID
        default:
            name = rpc.params?.objectValue?["name"]?.stringValue
        }
        if let name { request.setValue(try Self.headerSafe(name), forHTTPHeaderField: "Mcp-Name") }
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "MCP-Session-Id") }
        var authorization: (String, String)?
        for (header, reference) in headerReferences {
            let isAuthorization = header.caseInsensitiveCompare("Authorization") == .orderedSame
            let resolved: String
            if isAuthorization, let authorizationResolver { resolved = try await authorizationResolver(reference, endpoint) }
            else { resolved = try await resolver(reference) }
            let value = try Self.safeHeaderValue(resolved)
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            request.setValue(value, forHTTPHeaderField: header)
            if isAuthorization { authorization = (reference, value) }
        }
        for (header, value) in rpc.parameterHeaders {
            guard rpc.method == "tools/call", header.lowercased().hasPrefix("mcp-param-") else {
                throw MCPError.invalidConfiguration("Invalid MCP parameter header.")
            }
            request.setValue(try Self.headerSafe(value), forHTTPHeaderField: header)
        }
        try ensureCurrentSession(expectedSession, generation: expectedGeneration)
        var loaded: MCPHTTPResponse
        var handledRequests: [Data]?
        let wireVersion = request.value(forHTTPHeaderField: "MCP-Protocol-Version")
        let acceptsServerPing = rpc.method == "initialize" || wireVersion == MCPProtocol.legacy
        let rejectsServerRequests = rpc.method != "initialize" &&
            (wireVersion == MCPProtocol.current || rpc.params?.objectValue?["_meta"]?.objectValue?["io.modelcontextprotocol/protocolVersion"] == .string(MCPProtocol.current))
        let handler = serverRequestHandler ?? (acceptsServerPing && loader is any MCPHTTPEventDataLoading ? Self.rejectUnscopedRequest : nil)
        do {
            (loaded, handledRequests) = try await loadHTTP(request, handler: handler, authority: authority,
                expectedSession: expectedSession, expectedGeneration: expectedGeneration, expectedFence: expectedFence,
                acceptsServerPing: acceptsServerPing, rejectsServerRequests: rejectsServerRequests, expectedResponseID: rpc.id)
        }
        catch is CancellationError { throw MCPError.cancelled }
        try ensureCurrentSession(expectedSession, generation: expectedGeneration)
        try validateOriginAndSize(loaded)
        if loaded.response.statusCode == 401, let authorization, let authorizationRefresher,
           let replacement = try await authorizationRefresher(authorization.0, endpoint, authorization.1) {
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            if ["server/discover", "initialize", "tools/list", "resources/list", "resources/templates/list", "resources/read", "prompts/list", "prompts/get", "completion/complete"].contains(rpc.method) {
                request.setValue(try Self.safeHeaderValue(replacement), forHTTPHeaderField: "Authorization")
                do { (loaded, handledRequests) = try await loadHTTP(request, handler: handler, authority: authority,
                    expectedSession: expectedSession, expectedGeneration: expectedGeneration, expectedFence: expectedFence,
                    acceptsServerPing: acceptsServerPing, rejectsServerRequests: rejectsServerRequests, expectedResponseID: rpc.id) }
                catch is CancellationError { throw MCPError.cancelled }
                try ensureCurrentSession(expectedSession, generation: expectedGeneration)
                try validateOriginAndSize(loaded)
            } else {
                throw MCPError.unavailable("MCP authorization was refreshed after a rejected request. Check the remote outcome before retrying.")
            }
        }
        try ensureCurrentSession(expectedSession, generation: expectedGeneration)
        try expireSessionIfNecessary(loaded, expectedSession: expectedSession)
        if rpc.method == "server/discover", [400, 404].contains(loaded.response.statusCode),
           loaded.response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("application/json") == true,
           let candidate = try? JSONDecoder().decode(MCPRPCResponse.self, from: loaded.data),
           let error = candidate.error, [-32020, -32021, -32022, -32601].contains(error.code) {
            guard candidate.jsonrpc == "2.0", candidate.id == rpc.id, candidate.result == nil else { throw MCPError.mismatchedResponse }
            return candidate
        }
        // Modern Streamable HTTP uses 400 for protocol errors including a
        // missing client capability. Preserve recognized JSON-RPC errors only
        // after origin, session and response-ID checks; do not interpret auth
        // failures or legacy session-expiry responses as ordinary RPC errors.
        if wireVersion == MCPProtocol.current, loaded.response.statusCode == 400,
           loaded.response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("application/json") == true,
           let candidate = try? JSONDecoder().decode(MCPRPCResponse.self, from: loaded.data),
           let error = candidate.error, [-32020, -32021, -32022, -32600, -32601, -32602, -32700].contains(error.code) {
            guard candidate.jsonrpc == "2.0", candidate.id == rpc.id, candidate.result == nil else { throw MCPError.mismatchedResponse }
            return candidate
        }
        guard (200..<300).contains(loaded.response.statusCode) else { throw MCPError.http(status: loaded.response.statusCode) }
        let contentType = loaded.response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let payload: Data
        if contentType.contains("application/json") {
            guard handledRequests?.isEmpty != false else { throw MCPError.malformedMessage("Server requests require an SSE response") }
            payload = loaded.data
        }
        else if contentType.contains("text/event-stream") {
            // Streaming loaders have already delivered each event. Replaying a
            // notification here could revoke a newer list obtained meanwhile.
            let unstreamedChanges = loader is any MCPHTTPEventDataLoading ? nil : contentChanges
            payload = try Self.finalSSEData(loaded.data, handledRequests: handledRequests, changes: unstreamedChanges)
        }
        else { throw MCPError.invalidContentType(contentType) }
        let response: MCPRPCResponse
        do { response = try JSONDecoder().decode(MCPRPCResponse.self, from: payload) }
        catch { throw MCPError.malformedMessage(error.localizedDescription) }
        guard response.jsonrpc == "2.0", response.id == rpc.id,
              (response.result == nil) != (response.error == nil) else { throw MCPError.mismatchedResponse }
        // A subscription can be lost on the network callback thread before
        // this actor observes its completion. Never return that stale response.
        try MCPReplyAuthority().adding(expectedFence).commit {}
        if rpc.method == "initialize", let version = response.result?.objectValue?["protocolVersion"]?.stringValue,
           version == MCPProtocol.legacy {
            if let value = loaded.response.value(forHTTPHeaderField: "MCP-Session-Id") {
                guard !value.isEmpty, value.utf8.count <= 1_024,
                      value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }) else {
                    throw MCPError.malformedMessage("Invalid MCP session ID")
                }
                sessionID = value
            }
            negotiatedVersion = version
        }
        return response
    }

    public func notify(_ notification: MCPRPCNotification) async throws {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        let expectedSession = sessionID, expectedGeneration = generation, expectedFence = replyFence
        var request = URLRequest(url: endpoint); request.httpMethod = "POST"; request.httpBody = try encodeLine(notification)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(negotiatedVersion ?? (legacy ? MCPProtocol.legacy : MCPProtocol.current), forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(notification.method, forHTTPHeaderField: "Mcp-Method")
        if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "MCP-Session-Id") }
        for (header, reference) in headerReferences {
            let isAuthorization = header.caseInsensitiveCompare("Authorization") == .orderedSame
            let resolved: String
            if isAuthorization, let authorizationResolver { resolved = try await authorizationResolver(reference, endpoint) }
            else { resolved = try await resolver(reference) }
            let value = try Self.safeHeaderValue(resolved)
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            request.setValue(value, forHTTPHeaderField: header)
        }
        try ensureCurrentSession(expectedSession, generation: expectedGeneration)
        let loaded: MCPHTTPResponse
        do {
            if expectedSession != nil, let aware = loader as? any MCPHTTPSessionAwareDataLoading {
                loaded = try await aware.loadSessionAware(request, authority: MCPReplyAuthority().adding(expectedFence),
                    onEvent: nil, serverReply: false, onSessionExpired: { expectedFence.invalidate() })
            } else if let guarded = loader as? any MCPHTTPGuardedDataLoading {
                loaded = try await guarded.loadGuarded(request, authority: MCPReplyAuthority().adding(expectedFence), onEvent: nil)
            } else { loaded = try await loader.load(request) }
        }
        catch is CancellationError { throw MCPError.cancelled }
        catch let error as MCPError where error == .http(status: 404) && expectedSession != nil {
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            retireExpiredSession()
            throw error
        }
        try ensureCurrentSession(expectedSession, generation: expectedGeneration)
        try validateOriginAndSize(loaded)
        try expireSessionIfNecessary(loaded, expectedSession: expectedSession)
        guard (200..<300).contains(loaded.response.statusCode) else { throw MCPError.http(status: loaded.response.statusCode) }
        if notification.method == "notifications/initialized", negotiatedVersion == MCPProtocol.legacy,
           let streamLoader = loader as? any MCPHTTPStandaloneEventLoading, standaloneEvents == nil {
            standaloneEvents = Task { await self.listenForServerEvents(loader: streamLoader, session: expectedSession,
                generation: expectedGeneration, fence: expectedFence) }
        }
    }

    public func close() async {
        standaloneMonitoring.retire()
        standaloneEvents?.cancel(); standaloneEvents = nil
        modernSubscription?.cancel(); modernSubscription = nil
        modernSubscriptionState = nil
        modernSubscriptionReady?.cancel(); modernSubscriptionReady = nil
        for entry in resourceSubscriptions.values { entry.task.cancel(); entry.ready.cancel() }
        resourceSubscriptions.removeAll()
        replyFence.invalidate(); closed = true; generation &+= 1; cancelInteractions(); sessionID = nil; negotiatedVersion = nil
    }

    /// Wait for the server's acknowledgment before exposing a catalog. Once a
    /// stream is lost, retire the lease so rediscovery closes the notification gap.
    func startModernToolsSubscription(_ rpc: MCPRPCRequest) async throws {
        guard !closed, sessionID == nil, negotiatedVersion == nil, modernSubscription == nil,
              rpc.method == "subscriptions/listen", let streamLoader = loader as? any MCPHTTPModernSubscriptionLoading else {
            throw MCPError.capabilityUnavailable("MCP transport cannot safely subscribe to tool changes.")
        }
        let fence = replyFence, expectedGeneration = generation, ready = MCPInteractionDeadline<Void>()
        modernSubscriptionReady = ready
        defer { if modernSubscriptionReady === ready { modernSubscriptionReady = nil } }
        let requested = Set(rpc.params?.objectValue?["notifications"]?.objectValue?.compactMap { $0.value == .bool(true) ? $0.key : nil } ?? [])
        let state = MCPModernToolsSubscription(id: rpc.id, fence: fence, ready: ready, requested: requested, changes: contentChanges)
        modernSubscriptionState = state
        let task = Task { await self.runModernToolsSubscription(rpc, loader: streamLoader, state: state,
            ready: ready, fence: fence, generation: expectedGeneration) }
        modernSubscription = task
        do {
            try await withTaskCancellationHandler {
                try await ready.run(seconds: 10) {
                    try await Task.sleep(for: .seconds(600))
                    throw MCPError.timeout
                }
            } onCancel: { task.cancel() }
            try ensureCurrentSession(nil, generation: expectedGeneration)
            try MCPReplyAuthority().adding(fence).commit {}
        } catch {
            task.cancel()
            if !closed, generation == expectedGeneration, replyFence === fence {
                retireStandalone(error: (error as? MCPError) ?? .cancelled)
            }
            throw error
        }
    }

    func startModernResourceSubscription(_ rpc: MCPRPCRequest, uri: String,
                                         authority: MCPReplyAuthority) async throws -> Bool {
        guard !closed, sessionID == nil, negotiatedVersion == nil,
              resourceSubscriptions[rpc.id] == nil, resourceSubscriptions.count < 1_000,
              rpc.method == "subscriptions/listen", let streamLoader = loader as? any MCPHTTPModernSubscriptionLoading else {
            throw MCPError.capabilityUnavailable("MCP transport cannot safely subscribe to resource changes.")
        }
        let fence = replyFence, expectedGeneration = generation, ready = MCPInteractionDeadline<Void>()
        let state = MCPModernToolsSubscription(id: rpc.id, fence: fence, ready: ready,
            requested: [], requestedResources: [uri], changes: contentChanges)
        let task = Task { await self.runModernToolsSubscription(rpc, loader: streamLoader, state: state,
            ready: ready, fence: fence, generation: expectedGeneration, authority: authority) }
        resourceSubscriptions[rpc.id] = (task, ready)
        do {
            try await withTaskCancellationHandler {
                try await ready.run(seconds: 10) {
                    try await Task.sleep(for: .seconds(600)); throw MCPError.timeout
                }
            } onCancel: { task.cancel() }
            try ensureCurrentSession(nil, generation: expectedGeneration)
            try authority.adding(fence).commit {}
            if state.honorsResource(uri) { return true }
            cancelModernResourceSubscription(rpc.id)
            return false
        } catch {
            cancelModernResourceSubscription(rpc.id)
            throw error
        }
    }

    func cancelModernResourceSubscription(_ id: Int) {
        guard let entry = resourceSubscriptions.removeValue(forKey: id) else { return }
        entry.task.cancel(); entry.ready.cancel()
    }

    func modernListMonitoringAvailable(_ flag: String) -> Bool {
        !closed && modernSubscriptionState?.honors(flag) == true
    }

    private func runModernToolsSubscription(_ rpc: MCPRPCRequest, loader: any MCPHTTPModernSubscriptionLoading,
                                            state: MCPModernToolsSubscription, ready: MCPInteractionDeadline<Void>,
                                            fence: MCPReplyFence, generation expectedGeneration: UInt64,
                                            authority: MCPReplyAuthority = .init()) async {
        var override: (rejected: String, replacement: String)?
        var refreshed = false
        while !Task.isCancelled {
            var authorization: (reference: String, value: String)?
            do {
                try ensureCurrentSession(nil, generation: expectedGeneration)
                var request = URLRequest(url: endpoint, timeoutInterval: 3_600)
                request.httpMethod = "POST"; request.httpBody = try encodeLine(rpc)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue(MCPProtocol.current, forHTTPHeaderField: "MCP-Protocol-Version")
                request.setValue("subscriptions/listen", forHTTPHeaderField: "Mcp-Method")
                for (header, reference) in headerReferences {
                    let isAuthorization = header.caseInsensitiveCompare("Authorization") == .orderedSame
                    var value: String
                    if isAuthorization, let authorizationResolver { value = try await authorizationResolver(reference, endpoint) }
                    else { value = try await resolver(reference) }
                    try ensureCurrentSession(nil, generation: expectedGeneration)
                    if isAuthorization {
                        if let override, value == override.rejected { value = override.replacement }
                        authorization = (reference, value)
                    }
                    request.setValue(try Self.safeHeaderValue(value), forHTTPHeaderField: header)
                }
                // Modern subscriptions are POST-only and cannot resume an
                // earlier SSE cursor, even if arbitrary headers are configured.
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue(nil, forHTTPHeaderField: "Last-Event-ID")
                let outbound = request
                let load = Task.detached {
                    defer { if state.hasAcknowledged() && !Task.isCancelled { fence.invalidate() } }
                    return try await loader.loadModernSubscription(outbound, authority: authority.adding(fence)) { data, _ in
                        try state.receive(data)
                    }
                }
                let response = try await withTaskCancellationHandler { try await load.value } onCancel: { load.cancel() }
                try ensureCurrentSession(nil, generation: expectedGeneration)
                try validateOriginAndSize(response)
                if response.response.statusCode == 401 {
                    guard response.response.url == endpoint else { throw MCPError.unsafeRedirect }
                    throw MCPHTTPStandaloneUnauthorized(endpoint: endpoint)
                }
                guard (200..<300).contains(response.response.statusCode) else { throw MCPError.http(status: response.response.statusCode) }
                guard response.response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
                    throw MCPError.invalidContentType(response.response.value(forHTTPHeaderField: "Content-Type") ?? "")
                }
                throw MCPError.unavailable("MCP subscription ended; refresh the tool catalog.")
            } catch {
                guard !Task.isCancelled, !closed, generation == expectedGeneration, replyFence === fence else { return }
                if let challenge = error as? MCPHTTPStandaloneUnauthorized, challenge.endpoint == endpoint,
                   !refreshed, !state.hasAcknowledged(), let authorization, let authorizationRefresher {
                    refreshed = true
                    do {
                        guard let replacement = try await authorizationRefresher(authorization.reference, endpoint, authorization.value) else {
                            throw MCPError.http(status: 401)
                        }
                        try ensureCurrentSession(nil, generation: expectedGeneration)
                        try MCPReplyAuthority().adding(fence).commit {}
                        override = (authorization.value, try Self.safeHeaderValue(replacement))
                        continue
                    } catch { /* Fail closed below. */ }
                }
                guard !Task.isCancelled, !closed, generation == expectedGeneration, replyFence === fence else { return }
                let reason: MCPError
                if let challenge = error as? MCPHTTPStandaloneUnauthorized {
                    reason = challenge.endpoint == endpoint ? .http(status: 401) : .unsafeRedirect
                } else { reason = (error as? MCPError) ?? .unavailable("MCP subscription disconnected; refresh the tool catalog.") }
                fence.invalidate(); ready.cancel(error: reason)
                retireStandalone(error: reason)
                return
            }
        }
    }

    public func checkHealth() async throws {
        guard !closed else { throw terminalError ?? .unavailable("MCP transport is closed.") }
        try MCPReplyAuthority().adding(replyFence).commit {}
    }
    public func retirementFence() async -> MCPReplyFence? { replyFence }

    private func listenForServerEvents(loader: any MCPHTTPStandaloneEventLoading, session: String?,
                                       generation expectedGeneration: UInt64, fence: MCPReplyFence) async {
        let cursor = MCPStandaloneCursor()
        let changes = contentChanges
        let monitoring = standaloneMonitoring
        let reportsLifecycle = loader is any MCPHTTPStandaloneLifecycleReporting
        var credentialOverride: (rejected: String, replacement: String)?
        var refreshAttempted = false
        var replyRefreshAttempted = false
        while !Task.isCancelled {
            var challengedAuthorization: (reference: String, value: String)?
            let connected = MCPStandaloneConnectionState()
            do {
                try ensureCurrentSession(session, generation: expectedGeneration)
                var request = URLRequest(url: endpoint, timeoutInterval: 60)
                request.httpMethod = "GET"
                for (header, reference) in headerReferences {
                    var value: String
                    if header.caseInsensitiveCompare("Authorization") == .orderedSame, let authorizationResolver {
                        value = try await authorizationResolver(reference, endpoint)
                    } else { value = try await resolver(reference) }
                    try ensureCurrentSession(session, generation: expectedGeneration)
                    if header.caseInsensitiveCompare("Authorization") == .orderedSame {
                        if let override = credentialOverride {
                            if value == override.rejected { value = override.replacement }
                            else { credentialOverride = nil }
                        }
                        challengedAuthorization = (reference, value)
                    }
                    request.setValue(try Self.safeHeaderValue(value), forHTTPHeaderField: header)
                }
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                request.setValue(MCPProtocol.legacy, forHTTPHeaderField: "MCP-Protocol-Version")
                request.setValue(session, forHTTPHeaderField: "MCP-Session-Id")
                if let id = cursor.eventID(), !id.isEmpty { request.setValue(try Self.safeEventID(id), forHTTPHeaderField: "Last-Event-ID") }
                else { request.setValue(nil, forHTTPHeaderField: "Last-Event-ID") }
                let (events, continuation) = AsyncStream<MCPStandaloneEvent>.makeStream(bufferingPolicy: .bufferingOldest(32))
                let original = request
                let failure = MCPInteractionFailure()
                let monitoringAttempt = monitoring.beginAttempt()
                let load = Task {
                    defer { monitoring.disconnected(monitoringAttempt) }
                    return try await loader.loadStandaloneEvents(original, authority: MCPReplyAuthority().adding(fence),
                        onEvent: { data, id in
                            var incoming: MCPServerRequest?
                            if let data {
                                do {
                                    incoming = try Self.serverRequest(in: data)
                                    if incoming == nil, try !Self.isSSENotification(data, changes: changes) {
                                        throw MCPError.malformedMessage("Unexpected response on standalone SSE stream")
                                    }
                                } catch let error as MCPError where error == .toolCatalogChanged {
                                    fence.invalidate(); throw error
                                }
                            }
                            switch continuation.yield(.init(request: incoming, id: id)) {
                            case .enqueued: break
                            case .dropped, .terminated: throw MCPError.outputLimitExceeded
                            @unknown default: throw MCPError.outputLimitExceeded
                            }
                        }, onRetry: { cursor.setRetry($0) }, onConnected: {
                            connected.mark()
                            if reportsLifecycle { monitoring.connected(monitoringAttempt) }
                        }, onDisconnected: { monitoring.disconnected(monitoringAttempt) },
                        onSessionExpired: { fence.invalidate() })
                }
                let pump = Task {
                    do {
                        for await event in events {
                            try Task.checkCancellation()
                            if let incoming = event.request {
                                let reply: MCPServerReply
                                if incoming.method == "ping" {
                                    reply = Self.serverPingReply(incoming)
                                } else if incoming.method == "elicitation/create" {
                                    reply = .result(.object(["action": .string("cancel")]))
                                } else { reply = .error(.init(code: -32601, message: "Unsupported server request.")) }
                                try await self.sendServerReply(reply, id: incoming.id, original: original, loader: loader,
                                    expectedSession: session, expectedGeneration: expectedGeneration, expectedFence: fence)
                                connected.markReplyAccepted()
                            }
                            cursor.commit(event.id)
                        }
                    } catch { failure.set(error); load.cancel(); throw error }
                }
                try await withTaskCancellationHandler {
                    let result = await load.result
                    continuation.finish()
                    do { try await pump.value }
                    catch {
                        if case .failure(let loadError) = result, let reason = loadError as? MCPError,
                           reason == .toolCatalogChanged || (reason == .http(status: 404) && session != nil) {
                            throw reason
                        }
                        throw failure.get() ?? error
                    }
                    let response = try result.get()
                    try self.ensureCurrentSession(session, generation: expectedGeneration)
                    try self.validateOriginAndSize(response)
                    try self.expireSessionIfNecessary(response, expectedSession: session)
                    if response.response.statusCode == 401 {
                        guard response.response.url == self.endpoint else { throw MCPError.unsafeRedirect }
                        throw MCPHTTPStandaloneUnauthorized(endpoint: self.endpoint)
                    }
                    guard (200..<300).contains(response.response.statusCode) else { throw MCPError.http(status: response.response.statusCode) }
                    let contentType = response.response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                    guard contentType.contains("text/event-stream") else { throw MCPError.invalidContentType(contentType) }
                } onCancel: { continuation.finish(); load.cancel(); pump.cancel() }
                refreshAttempted = false
                if connected.wasReplyAccepted() { replyRefreshAttempted = false }
            } catch {
                if Task.isCancelled { return }
                guard !closed, generation == expectedGeneration, sessionID == session, replyFence === fence else { return }
                if connected.wasConnected() { refreshAttempted = false }
                if connected.wasReplyAccepted() { replyRefreshAttempted = false }
                if let challenge = error as? MCPHTTPStandaloneUnauthorized {
                    guard challenge.endpoint == endpoint else {
                        retireStandalone(error: .unsafeRedirect); return
                    }
                    let alreadyAttempted = challenge.source == .serverReply ? replyRefreshAttempted : refreshAttempted
                    guard !alreadyAttempted, let authorization = challengedAuthorization,
                          let authorizationRefresher else {
                        retireStandalone(error: .http(status: 401)); return
                    }
                    if challenge.source == .serverReply { replyRefreshAttempted = true }
                    else { refreshAttempted = true }
                    do {
                        guard let replacement = try await authorizationRefresher(authorization.reference, endpoint, authorization.value) else {
                            try ensureCurrentSession(session, generation: expectedGeneration)
                            retireStandalone(error: .http(status: 401)); return
                        }
                        try ensureCurrentSession(session, generation: expectedGeneration)
                        credentialOverride = (authorization.value, try Self.safeHeaderValue(replacement))
                        continue
                    } catch {
                        guard !Task.isCancelled, !closed, generation == expectedGeneration, sessionID == session,
                              replyFence === fence else { return }
                        retireStandalone(error: .http(status: 401)); return
                    }
                }
                if let error = error as? MCPError {
                    if error == .http(status: 405) { return }
                    if error == .http(status: 401) { retireStandalone(error: error); return }
                    if error == .http(status: 404), session != nil { retireExpiredSession(); return }
                    if error == .toolCatalogChanged {
                        terminalError = error; fence.invalidate(); closed = true; generation &+= 1
                        cancelInteractions(); sessionID = nil; negotiatedVersion = nil
                        return
                    }
                    switch error {
                    case .unsafeRedirect, .insecureEndpoint, .malformedMessage, .invalidContentType, .invalidConfiguration:
                        terminalError = error; fence.invalidate(); closed = true; generation &+= 1
                        cancelInteractions(); sessionID = nil; negotiatedVersion = nil
                        return
                    default: break
                    }
                }
            }
            do { try await Task.sleep(for: .milliseconds(cursor.retryMilliseconds())) } catch { return }
        }
    }

    private func retireStandalone(error: MCPError) {
        standaloneMonitoring.retire()
        standaloneEvents?.cancel(); standaloneEvents = nil
        modernSubscription?.cancel(); modernSubscription = nil
        modernSubscriptionState = nil
        modernSubscriptionReady?.cancel(error: error); modernSubscriptionReady = nil
        for entry in resourceSubscriptions.values { entry.task.cancel(); entry.ready.cancel(error: error) }
        resourceSubscriptions.removeAll()
        terminalError = error; replyFence.invalidate(); closed = true; generation &+= 1
        cancelInteractions(); sessionID = nil; negotiatedVersion = nil
    }

    private func cancelInteractions() {
        let deadlines = Array(activeInteractions.values)
        activeInteractions.removeAll()
        for deadline in deadlines { deadline.cancel() }
    }

    private static let rejectUnscopedRequest: MCPServerRequestHandler = { _ in
        throw MCPError.capabilityUnavailable("MCP server requested an interaction this client cannot handle yet.")
    }

    private static func serverPingReply(_ request: MCPServerRequest) -> MCPServerReply {
        guard request.params == nil || request.params?.objectValue != nil else {
            return .error(.init(code: -32602, message: "Invalid ping parameters."))
        }
        return .result(.object([:]))
    }

    private func loadHTTP(_ request: URLRequest, handler: MCPServerRequestHandler?, authority: MCPReplyAuthority?,
                          expectedSession: String?, expectedGeneration: UInt64,
                          expectedFence: MCPReplyFence, acceptsServerPing: Bool,
                          rejectsServerRequests: Bool, expectedResponseID: Int) async throws -> (MCPHTTPResponse, [Data]?) {
        let changes = contentChanges
        guard let handler else {
            let onEvent: @Sendable (Data) throws -> Void = { value in
                do { _ = try Self.isSSENotification(value, changes: changes) }
                catch let error as MCPError where error == .toolCatalogChanged {
                    expectedFence.invalidate(); throw error
                }
            }
            if negotiatedVersion == MCPProtocol.legacy, let resumable = loader as? any MCPHTTPResumableDataLoading {
                let effectiveAuthority = (authority ?? .init()).adding(expectedFence)
                return (try await resumable.loadResumable(request, authority: effectiveAuthority,
                    onEvent: onEvent, onAuthorizationRejected: { rejected in
                        try await self.refreshResumableAuthorization(rejected, session: expectedSession,
                            generation: expectedGeneration, authority: effectiveAuthority)
                    }, onSessionExpired: { expectedFence.invalidate() }), nil)
            }
            if expectedSession != nil, let aware = loader as? any MCPHTTPSessionAwareDataLoading {
                return (try await aware.loadSessionAware(request, authority: authority?.adding(expectedFence),
                    onEvent: onEvent, serverReply: false, onSessionExpired: { expectedFence.invalidate() }), nil)
            }
            if let authority {
                guard let guarded = loader as? any MCPHTTPGuardedDataLoading else {
                    throw MCPError.capabilityUnavailable("The configured HTTP loader cannot safely start an authorized tool call.")
                }
                return (try await guarded.loadGuarded(request, authority: authority.adding(expectedFence), onEvent: onEvent), nil)
            }
            if let eventLoader = loader as? any MCPHTTPEventDataLoading {
                let response = try await eventLoader.load(request, onEvent: onEvent)
                return (response, nil)
            }
            return (try await loader.load(request), nil)
        }
        guard let eventLoader = loader as? any MCPHTTPEventDataLoading else {
            throw MCPError.capabilityUnavailable("The configured HTTP loader cannot handle server requests.")
        }
        let id = UUID(), deadline = MCPInteractionDeadline<MCPInteractiveHTTPResponse>()
        activeInteractions[id] = deadline
        defer { activeInteractions.removeValue(forKey: id) }
        let exchange = try await deadline.run(seconds: request.timeoutInterval) {
            try await self.loadInteractively(request, loader: eventLoader, handler: handler,
                                             expectedSession: expectedSession, expectedGeneration: expectedGeneration,
                                             expectedFence: expectedFence, authority: authority, acceptsServerPing: acceptsServerPing,
                                             rejectsServerRequests: rejectsServerRequests, expectedResponseID: expectedResponseID)
        }
        return (exchange.response, exchange.handled)
    }

    private func loadInteractively(_ request: URLRequest, loader: any MCPHTTPEventDataLoading,
                                   handler: @escaping MCPServerRequestHandler,
                                   expectedSession: String?, expectedGeneration: UInt64,
                                   expectedFence: MCPReplyFence, authority: MCPReplyAuthority?,
                                   acceptsServerPing: Bool, rejectsServerRequests: Bool,
                                   expectedResponseID: Int) async throws -> MCPInteractiveHTTPResponse {
        let changes = contentChanges
        let (events, continuation) = AsyncStream<MCPServerInteractionEvent>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let failure = MCPInteractionFailure()
        let credentials = MCPInteractionCredentials(authorization: request.value(forHTTPHeaderField: "Authorization"))
        let initializationHeaders = MCPInitializationHeaders()
        let lifecycle = MCPHTTPInteractionLifecycle()
        let initializing = request.value(forHTTPHeaderField: "Mcp-Method") == "initialize"
        let load = Task {
            let onEvent: @Sendable (Data) throws -> Void = { value in
                do {
                    let enqueue: (MCPServerInteractionEvent) throws -> Void = { event in
                        switch continuation.yield(event) {
                        case .enqueued: break
                        case .dropped, .terminated: throw MCPError.outputLimitExceeded
                        @unknown default: throw MCPError.outputLimitExceeded
                        }
                    }
                    if let incoming = try Self.serverRequest(in: value) {
                        if rejectsServerRequests {
                            throw MCPError.capabilityUnavailable("Modern MCP does not allow server-initiated requests on the transport.")
                        }
                        if initializing && incoming.method != "ping" {
                            throw MCPError.capabilityUnavailable("Only ping is supported during MCP initialization.")
                        }
                        let (form, ended) = try lifecycle.register(incoming, isPing: acceptsServerPing && incoming.method == "ping")
                        try enqueue(.request(incoming, value, form))
                        if ended, let form { try enqueue(.terminal([form])) }
                    } else if let cancelledID = try Self.serverCancellationID(in: value) {
                        if let form = lifecycle.cancel(cancelledID) { try enqueue(.serverCancelled(form)) }
                    } else if try !Self.isSSENotification(value, changes: changes) {
                        let response: MCPRPCResponse
                        do { response = try JSONDecoder().decode(MCPRPCResponse.self, from: value) }
                        catch { throw MCPError.malformedMessage("Invalid SSE response") }
                        guard response.jsonrpc == "2.0", response.id == expectedResponseID,
                              (response.result == nil) != (response.error == nil) else { throw MCPError.mismatchedResponse }
                        try enqueue(.terminal(try lifecycle.finish()))
                    }
                } catch {
                    if let error = error as? MCPError, error == .toolCatalogChanged { expectedFence.invalidate() }
                    failure.set(error)
                    throw error
                }
            }
            if initializing, let initial = loader as? any MCPHTTPInitializationEventLoading {
                return try await initial.loadInitialization(request, authority: (authority ?? .init()).adding(expectedFence),
                    onEvent: onEvent, onResponseHeaders: { initializationHeaders.record($0) })
            }
            if self.negotiatedVersion == MCPProtocol.legacy, let resumable = loader as? any MCPHTTPResumableDataLoading {
                let effectiveAuthority = (authority ?? .init()).adding(expectedFence)
                return try await resumable.loadResumable(request, authority: effectiveAuthority,
                    onEvent: onEvent, onAuthorizationRejected: { rejected in
                        try await self.refreshResumableAuthorization(rejected, session: expectedSession,
                            generation: expectedGeneration, authority: effectiveAuthority)
                    }, onAuthorizationUpdated: { credentials.update($0) }, onSessionExpired: { expectedFence.invalidate() })
            }
            if expectedSession != nil, let aware = loader as? any MCPHTTPSessionAwareDataLoading {
                return try await aware.loadSessionAware(request, authority: authority?.adding(expectedFence),
                    onEvent: onEvent, serverReply: false, onSessionExpired: { expectedFence.invalidate() })
            }
            if let authority {
                guard let guarded = loader as? any MCPHTTPGuardedDataLoading else {
                    throw MCPError.capabilityUnavailable("The configured HTTP loader cannot safely start an authorized tool call.")
                }
                return try await guarded.loadGuarded(request, authority: authority.adding(expectedFence), onEvent: onEvent)
            }
            return try await loader.load(request, onEvent: onEvent)
        }
        let pump = Task {
            do {
                return try await withThrowingTaskGroup(of: Void.self, returning: [Data].self) { group in
                    var handled: [Data] = []
                    let (forms, formContinuation) = AsyncStream<MCPHTTPFormRequest>.makeStream(bufferingPolicy: .bufferingOldest(64))
                    defer { formContinuation.finish() }
                    let send: @Sendable (MCPServerRequest, MCPServerReply, Bool) async throws -> Void = { incoming, reply, independent in
                        try Task.checkCancellation()
                        var currentRequest = request
                        currentRequest.setValue(credentials.authorization(), forHTTPHeaderField: "Authorization")
                        let initializationSession: String?
                        if initializing && incoming.method == "ping" {
                            guard let endpoint = request.url else { throw MCPError.insecureEndpoint }
                            initializationSession = try initializationHeaders.sessionID(endpoint: endpoint)
                        } else { initializationSession = nil }
                        try await self.sendServerReply(reply, id: incoming.id, original: currentRequest,
                            loader: loader, expectedSession: expectedSession, expectedGeneration: expectedGeneration,
                            expectedFence: expectedFence, originalAuthority: independent ? nil : authority,
                            initializing: initializing, initializationSession: initializationSession, credentials: credentials)
                    }
                    group.addTask {
                        do {
                            for await form in forms {
                                if lifecycle.isCancelled(form) { continue }
                                do {
                                    let reply = try await form.deadline.run(seconds: request.timeoutInterval) {
                                        let handoff = (authority ?? MCPReplyAuthority()).adding(expectedFence).adding(form.handoffFence)
                                        return try await handler(form.request.guardedForHandoff(handoff))
                                    }
                                    form.handoffFence.invalidate()
                                    try Task.checkCancellation()
                                    guard lifecycle.choose(form) else { continue }
                                    try await send(form.request, reply, false)
                                } catch {
                                    form.handoffFence.invalidate()
                                    if lifecycle.isCancelled(form), error is CancellationError || (error as? MCPError) == .cancelled { continue }
                                    throw error
                                }
                            }
                        } catch { failure.set(error); load.cancel(); throw error }
                    }
                    for await event in events {
                        try Task.checkCancellation()
                        switch event {
                        case .request(let incoming, let data, let form):
                            handled.append(data)
                            if let form {
                                if !lifecycle.isCancelled(form) {
                                    switch formContinuation.yield(form) {
                                    case .enqueued: break
                                    case .dropped, .terminated: throw MCPError.outputLimitExceeded
                                    @unknown default: throw MCPError.outputLimitExceeded
                                    }
                                }
                            } else {
                                group.addTask {
                                    do { try await send(incoming, Self.serverPingReply(incoming), true) }
                                    catch { failure.set(error); load.cancel(); throw error }
                                }
                            }
                        case .terminal(let cancelled):
                            for form in cancelled { form.deadline.cancel() }
                            for form in cancelled {
                                group.addTask {
                                    let reply: MCPServerReply = form.request.method == "elicitation/create"
                                        ? .result(.object(["action": .string("cancel")]))
                                        : .error(.init(code: -32800, message: "Request cancelled."))
                                    let deadline = MCPInteractionDeadline<Void>()
                                    do {
                                        try await deadline.run(seconds: min(max(0.1, request.timeoutInterval), 2)) {
                                            try await send(form.request, reply, true)
                                        }
                                    } catch { /* The call has already ended; cancellation is best effort. */ }
                                }
                            }
                        case .serverCancelled(let form):
                            form.deadline.cancel()
                        }
                    }
                    formContinuation.finish()
                    try await group.waitForAll()
                    return handled
                }
            } catch {
                failure.set(error); load.cancel(); throw error
            }
        }
        defer { lifecycle.invalidateHandoffs(); continuation.finish(); load.cancel(); pump.cancel() }
        return try await withTaskCancellationHandler {
            let loaded: MCPHTTPResponse
            do { loaded = try await load.value }
            catch { if let error = failure.get() { throw error }; throw error }
            continuation.finish()
            let handled = try await pump.value
            if initializing, let endpoint = request.url {
                try initializationHeaders.verifyFinal(loaded.response, endpoint: endpoint)
            }
            return MCPInteractiveHTTPResponse(response: loaded, handled: handled)
        } onCancel: { lifecycle.invalidateHandoffs(); continuation.finish(); load.cancel(); pump.cancel() }
    }

    private func sendServerReply(_ reply: MCPServerReply, id: MCPServerRequestID, original: URLRequest,
                                 loader: any MCPHTTPEventDataLoading, expectedSession: String?, expectedGeneration: UInt64,
                                 expectedFence: MCPReplyFence, originalAuthority: MCPReplyAuthority? = nil,
                                 initializing: Bool = false, initializationSession: String? = nil,
                                 credentials: MCPInteractionCredentials? = nil) async throws {
        try ensureOpen()
        guard sessionID == expectedSession, generation == expectedGeneration else { throw MCPError.cancelled }
        var request = original
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(nil, forHTTPHeaderField: "Last-Event-ID")
        if initializing {
            request.setValue(MCPProtocol.legacy, forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue(initializationSession, forHTTPHeaderField: "MCP-Session-Id")
        }
        let body = try encodeLine(MCPServerResponse(id: id, reply: reply))
        guard body.count <= Self.maximumResponseBytes else { throw MCPError.outputLimitExceeded }
        request.httpBody = body
        request.setValue(nil, forHTTPHeaderField: "Mcp-Method")
        request.setValue(nil, forHTTPHeaderField: "Mcp-Name")
        try Task.checkCancellation()
        let replyAuthority = reply.authority.combining(originalAuthority ?? .init()).adding(expectedFence)
        var response: MCPHTTPResponse
        do {
            if expectedSession != nil, let aware = loader as? any MCPHTTPSessionAwareDataLoading {
                response = try await aware.loadSessionAware(request, authority: replyAuthority,
                    onEvent: nil, serverReply: true, onSessionExpired: { expectedFence.invalidate() })
            } else { response = try await loader.loadServerReply(request, authority: replyAuthority) }
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            try validateOriginAndSize(response)
            guard response.response.url == endpoint else { throw MCPError.unsafeRedirect }
            try expireSessionIfNecessary(response, expectedSession: expectedSession)
            if original.httpMethod?.uppercased() != "GET", response.response.statusCode == 401,
               let rejected = request.value(forHTTPHeaderField: "Authorization"), authorizationRefresher != nil {
                let refresh = MCPInteractionDeadline<String?>()
                let replacement = try await refresh.run(seconds: max(0.1, original.timeoutInterval)) {
                    try await self.refreshResumableAuthorization(rejected, session: expectedSession,
                        generation: expectedGeneration, authority: replyAuthority)
                }
                guard let replacement else { throw MCPError.http(status: 401) }
                try ensureCurrentSession(expectedSession, generation: expectedGeneration)
                try replyAuthority.commit {}
                let selected = credentials?.replaceIfCurrent(rejected, with: replacement) ?? replacement
                request.setValue(try Self.safeHeaderValue(selected), forHTTPHeaderField: "Authorization")
                if expectedSession != nil, let aware = loader as? any MCPHTTPSessionAwareDataLoading {
                    response = try await aware.loadSessionAware(request, authority: replyAuthority,
                        onEvent: nil, serverReply: true, onSessionExpired: { expectedFence.invalidate() })
                } else { response = try await loader.loadServerReply(request, authority: replyAuthority) }
            }
        } catch let error as MCPError where error == .http(status: 404) && expectedSession != nil {
            try ensureCurrentSession(expectedSession, generation: expectedGeneration)
            retireExpiredSession()
            throw error
        }
        try ensureOpen()
        guard sessionID == expectedSession, generation == expectedGeneration else { throw MCPError.cancelled }
        try validateOriginAndSize(response)
        guard response.response.url == endpoint else { throw MCPError.unsafeRedirect }
        try expireSessionIfNecessary(response, expectedSession: expectedSession)
        if original.httpMethod?.uppercased() == "GET", response.response.statusCode == 401 {
            throw MCPHTTPStandaloneUnauthorized(endpoint: endpoint, source: .serverReply)
        }
        guard response.response.statusCode == 202, response.data.isEmpty else {
            throw MCPError.unavailable("MCP server did not accept the client response.")
        }
    }

    private func refreshResumableAuthorization(_ rejected: String, session: String?, generation: UInt64,
                                                authority: MCPReplyAuthority) async throws -> String? {
        try ensureCurrentSession(session, generation: generation)
        try authority.commit {}
        guard let reference = headerReferences.first(where: { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame })?.value,
              let authorizationRefresher else { return nil }
        let replacement = try await authorizationRefresher(reference, endpoint, rejected)
        try ensureCurrentSession(session, generation: generation)
        try authority.commit {}
        return try replacement.map(Self.safeHeaderValue)
    }

    private func ensureOpen() throws {
        guard !closed else { throw terminalError ?? .cancelled }
        guard !Task.isCancelled else { throw MCPError.cancelled }
    }

    private func ensureCurrentSession(_ expectedSession: String?, generation expectedGeneration: UInt64) throws {
        try ensureOpen()
        guard generation == expectedGeneration, sessionID == expectedSession else { throw MCPError.cancelled }
    }

    /// A 404 for an identified session requires a new initialization. Retire
    /// this connection synchronously before another suspended call can send;
    /// callers must rediscover the catalog before using a replacement session.
    private func expireSessionIfNecessary(_ response: MCPHTTPResponse, expectedSession: String?) throws {
        guard expectedSession != nil, response.response.statusCode == 404 else { return }
        retireExpiredSession()
        throw MCPError.http(status: 404)
    }

    private func retireExpiredSession() {
        retireStandalone(error: .http(status: 404))
    }

    private func validateOriginAndSize(_ loaded: MCPHTTPResponse) throws {
        guard let finalURL = loaded.response.url, Self.sameOrigin(endpoint, finalURL),
              !(endpoint.scheme == "https" && finalURL.scheme != "https") else { throw MCPError.unsafeRedirect }
        if !headerReferences.isEmpty, finalURL != endpoint { throw MCPError.unsafeRedirect }
        guard loaded.data.count <= Self.maximumResponseBytes else { throw MCPError.outputLimitExceeded }
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased() && lhs.host?.lowercased() == rhs.host?.lowercased() && lhs.portOrDefault == rhs.portOrDefault
    }
    private static func headerSafe(_ value: String) throws -> String {
        let bytes = value.utf8
        let ambiguous = value.hasPrefix("=?base64?") && value.hasSuffix("?=")
        let edgeWhitespace = bytes.first.map { $0 == 0x20 || $0 == 0x09 } == true || bytes.last.map { $0 == 0x20 || $0 == 0x09 } == true
        let plain = !value.isEmpty && !ambiguous && !edgeWhitespace && bytes.allSatisfy { $0 == 0x09 || (0x20...0x7e).contains($0) }
        let result = plain ? value : "=?base64?\(Data(bytes).base64EncodedString())?="
        guard result.utf8.count <= 8_192 else { throw MCPError.invalidConfiguration("MCP name header is too long.") }
        return result
    }
    static func safeHeaderValue(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 8_192,
              value.unicodeScalars.allSatisfy({ $0.value == 0x09 || ($0.value >= 0x20 && $0.value <= 0x7e) }) else {
            throw MCPError.invalidConfiguration("Resolved MCP header value is invalid.")
        }
        return value
    }
    private static func safeEventID(_ value: String) throws -> String {
        guard value.utf8.count <= 8_192,
              value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) else {
            throw MCPError.malformedMessage("Invalid SSE event ID")
        }
        return value
    }
    static func finalSSEData(_ data: Data, handledRequests: [Data]? = nil, changes: MCPContentChangeFeed? = nil) throws -> Data {
        var response: Data?
        var handledCount = 0
        var stream = MCPServerEventStream()
        func inspect(_ value: Data) throws {
            if let handledRequests, try serverRequest(in: value) != nil {
                guard handledCount < handledRequests.count, handledRequests[handledCount] == value else {
                    throw MCPError.capabilityUnavailable("MCP server request was not handled by this exchange.")
                }
                handledCount += 1
                return
            }
            if try isSSENotification(value, changes: changes) { return }
            guard response == nil else { throw MCPError.malformedMessage("Multiple SSE responses") }
            response = value
        }
        try stream.append(data, onEvent: inspect)
        try stream.end(onEvent: inspect)
        guard handledCount == (handledRequests?.count ?? 0) else {
            throw MCPError.malformedMessage("Handled server request is missing from the response")
        }
        guard let response else { throw MCPError.malformedMessage("SSE contained no response") }
        return response
    }

    /// Returns true for notifications; throws for unsupported requests.
    private static func serverCancellationID(in value: Data) throws -> MCPServerRequestID? {
        guard let object = (try? JSONSerialization.jsonObject(with: value)) as? [String: Any],
              object["method"] as? String == "notifications/cancelled", object["id"] == nil else { return nil }
        struct Cancellation: Decodable {
            struct Parameters: Decodable { let requestId: MCPServerRequestID }
            let params: Parameters
        }
        do { return try JSONDecoder().decode(Cancellation.self, from: value).params.requestId }
        catch { throw MCPError.malformedMessage("Invalid MCP server cancellation") }
    }

    static func isSSENotification(_ value: Data, changes: MCPContentChangeFeed? = nil) throws -> Bool {
        guard value.count <= maximumResponseBytes,
              let object = (try? JSONSerialization.jsonObject(with: value)) as? [String: Any],
              object["jsonrpc"] as? String == "2.0" else {
            throw MCPError.malformedMessage("Invalid SSE JSON-RPC event")
        }
        guard object.keys.contains("method") else { return false }
        guard let method = object["method"] as? String, !method.isEmpty,
              object["result"] == nil, object["error"] == nil else {
            throw MCPError.malformedMessage("Invalid SSE server message")
        }
        if object.keys.contains("id") {
            throw MCPError.capabilityUnavailable("MCP server requested an interaction this client cannot handle yet.")
        }
        try validateNotification(method: method, object: object)
        if method == "notifications/resources/updated" {
            guard let uri = (object["params"] as? [String: Any])?["uri"] as? String else {
                throw MCPError.malformedMessage("Invalid resource update URI")
            }
            try MCPContentChangeFeed.validateResourceURI(uri)
        }
        try changes?.observeNotification(method: method, params: object["params"] as? [String: Any])
        return true
    }

    static func serverRequest(in value: Data) throws -> MCPServerRequest? {
        guard value.count <= maximumResponseBytes,
              let object = (try? JSONSerialization.jsonObject(with: value)) as? [String: Any],
              object["jsonrpc"] as? String == "2.0" else {
            throw MCPError.malformedMessage("Invalid SSE JSON-RPC event")
        }
        guard object.keys.contains("method") else { return nil }
        guard let method = object["method"] as? String, !method.isEmpty,
              object["result"] == nil, object["error"] == nil else {
            throw MCPError.malformedMessage("Invalid SSE server message")
        }
        guard object.keys.contains("id") else {
            try validateNotification(method: method, object: object)
            return nil
        }
        do { return try JSONDecoder().decode(MCPServerRequest.self, from: value) }
        catch { throw MCPError.malformedMessage("Invalid SSE server request") }
    }

    private static func validateNotification(method: String, object: [String: Any]) throws {
        guard object["params"] == nil || object["params"] is [String: Any] else {
            throw MCPError.malformedMessage("Invalid MCP server notification")
        }
        if method == "notifications/tools/list_changed" { throw MCPError.toolCatalogChanged }
    }
}

private final class MCPInitializationHeaders: @unchecked Sendable {
    private let lock = NSLock()
    private var response: HTTPURLResponse?
    private var used = false
    private var repeated = false
    func record(_ value: HTTPURLResponse) {
        lock.lock(); defer { lock.unlock() }
        if response == nil { response = value } else { repeated = true }
    }
    func sessionID(endpoint: URL) throws -> String? {
        lock.lock(); let response = self.response, repeated = self.repeated; used = true; lock.unlock()
        guard !repeated else { throw MCPError.malformedMessage("Repeated MCP initialization headers") }
        guard let response else { throw MCPError.capabilityUnavailable("The HTTP loader cannot verify initialization response headers before a server request.") }
        return try Self.sessionID(response, endpoint: endpoint)
    }
    func verifyFinal(_ final: HTTPURLResponse, endpoint: URL) throws {
        lock.lock(); let response = self.response, used = self.used, repeated = self.repeated; lock.unlock()
        guard used, let response else { return }
        guard !repeated else { throw MCPError.malformedMessage("Repeated MCP initialization headers") }
        guard try Self.sessionID(response, endpoint: endpoint) == Self.sessionID(final, endpoint: endpoint),
              response.statusCode == final.statusCode else {
            throw MCPError.malformedMessage("MCP initialization headers changed during the stream")
        }
    }
    private static func sessionID(_ response: HTTPURLResponse, endpoint: URL) throws -> String? {
        guard response.url == endpoint else { throw MCPError.unsafeRedirect }
        guard (200..<300).contains(response.statusCode) else { throw MCPError.http(status: response.statusCode) }
        let contentType = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard contentType.contains("text/event-stream") else { throw MCPError.invalidContentType(contentType) }
        guard let value = response.value(forHTTPHeaderField: "MCP-Session-Id") else { return nil }
        guard !value.isEmpty, value.utf8.count <= 1_024,
              value.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7e }) else {
            throw MCPError.malformedMessage("Invalid MCP session ID")
        }
        return value
    }
}

private final class MCPInteractionCredentials: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    init(authorization: String?) { value = authorization }
    func update(_ authorization: String) { lock.lock(); value = authorization; lock.unlock() }
    func replaceIfCurrent(_ rejected: String, with replacement: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if value == nil || value == rejected { value = replacement }
        return value ?? replacement
    }
    func authorization() -> String? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class MCPResponseResumeState: @unchecked Sendable {
    private let lock = NSLock()
    private var lastID: String?
    private var retryDelay: UInt64 = 1_000
    private var encoded = Data()
    private var response = false

    func record(data: Data?, id: String?) throws {
        lock.lock(); defer { lock.unlock() }
        if let data {
            guard let string = String(data: data, encoding: .utf8) else { throw MCPError.malformedMessage("SSE was not UTF-8") }
            var event = Data()
            for line in string.split(separator: "\n", omittingEmptySubsequences: false) {
                event.append(contentsOf: "data: ".utf8); event.append(contentsOf: line.utf8); event.append(10)
            }
            event.append(10)
            guard event.count <= MCPHTTPTransport.maximumResponseBytes - encoded.count else { throw MCPError.outputLimitExceeded }
            encoded.append(event)
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               object["jsonrpc"] as? String == "2.0", object["method"] == nil, object["id"] != nil { response = true }
        }
        if let id { lastID = id }
    }
    func setRetry(_ value: UInt64) { lock.lock(); retryDelay = value; lock.unlock() }
    func cursor() -> String? { lock.lock(); defer { lock.unlock() }; return lastID }
    func retry() -> UInt64 { lock.lock(); defer { lock.unlock() }; return retryDelay }
    func hasResponse() -> Bool { lock.lock(); defer { lock.unlock() }; return response }
    func body() -> Data { lock.lock(); defer { lock.unlock() }; return encoded }
}

private struct MCPStandaloneEvent: Sendable {
    let request: MCPServerRequest?
    let id: String?
}

/// The event stream and all watches use the same lock at registration and
/// loss, so no watch can become valid between detecting a gap and revocation.
final class MCPStandaloneMonitoring: @unchecked Sendable {
    private let lock = NSLock()
    private var feed: MCPContentChangeFeed?
    private var attempt: UUID?
    private var available = false
    private var retired = false

    init(feed: MCPContentChangeFeed? = nil) { self.feed = feed }
    func setFeed(_ value: MCPContentChangeFeed) {
        lock.lock(); defer { lock.unlock() }
        guard !retired, feed !== value else { return }
        if available { feed?.monitoringBoundaryChanged() }
        feed = value
        if available { value.monitoringBoundaryChanged() }
    }
    func beginAttempt() -> UUID {
        lock.lock(); defer { lock.unlock() }
        if available { available = false; feed?.monitoringBoundaryChanged() }
        let id = UUID(); attempt = id; return id
    }
    func connected(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard !retired, attempt == id, !available else { return }
        available = true
        // Lists fetched while disconnected must be refreshed after reconnect.
        feed?.monitoringBoundaryChanged()
    }
    func disconnected(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard !retired, attempt == id else { return }
        attempt = nil
        if available { available = false; feed?.monitoringBoundaryChanged() }
    }
    func makeWatch(uri: String, feed: MCPContentChangeFeed) throws -> MCPResourceChangeWatch? {
        lock.lock(); defer { lock.unlock() }
        guard !retired, available, self.feed === feed else { return nil }
        return try feed.watchResource(uri: uri)
    }
    func isAvailable() -> Bool { lock.lock(); defer { lock.unlock() }; return !retired && available }
    func retire() {
        lock.lock(); defer { lock.unlock() }
        guard !retired else { return }
        retired = true; attempt = nil
        if available { available = false; feed?.monitoringBoundaryChanged() }
    }
}

private final class MCPStandaloneConnectionState: @unchecked Sendable {
    private let lock = NSLock()
    private var connected = false
    private var replyAccepted = false
    func mark() { lock.lock(); connected = true; lock.unlock() }
    func wasConnected() -> Bool { lock.lock(); defer { lock.unlock() }; return connected }
    func markReplyAccepted() { lock.lock(); replyAccepted = true; lock.unlock() }
    func wasReplyAccepted() -> Bool { lock.lock(); defer { lock.unlock() }; return replyAccepted }
}

private final class MCPStandaloneCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    private var retry: UInt64 = 1_000
    func eventID() -> String? { lock.lock(); defer { lock.unlock() }; return id }
    func commit(_ value: String?) { if let value { lock.lock(); id = value; lock.unlock() } }
    func setRetry(_ value: UInt64) { lock.lock(); retry = value; lock.unlock() }
    func retryMilliseconds() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return Int64(min(UInt64(Int64.max), max(100, retry)))
    }
}

private extension URL {
    var portOrDefault: Int? { port ?? (scheme?.lowercased() == "https" ? 443 : scheme?.lowercased() == "http" ? 80 : nil) }
}
