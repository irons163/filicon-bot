import Foundation

/// A per-request delegate enforces limits while bytes arrive, even when the
/// injected session has its own delegate. It never buffers more than the
/// configured maximum and applies an absolute deadline to ordinary responses.
/// Standalone streams remain open and bound each event instead of total bytes.
final class MCPBoundedHTTPTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: URL
    private let maximumBytes: Int
    private let timeout: TimeInterval
    private let allowRedirects: Bool
    private let method: String
    private let onEvent: (@Sendable (Data) throws -> Void)?
    private let authority: MCPReplyAuthority?
    private let onSessionExpired: (@Sendable () -> Void)?
    private let onStreamEvent: (@Sendable (Data?, String?) throws -> Void)?
    private let onTypedStreamEvent: (@Sendable (Data?, String?, String) throws -> Void)?
    private let onStreamRetry: (@Sendable (UInt64) -> Void)?
    private let onStreamConnected: (@Sendable () -> Void)?
    private let onStreamEnded: (@Sendable () -> Void)?
    private let onResponseEvent: (@Sendable (Data?, String?) throws -> Void)?
    private let onResponseRetry: (@Sendable (UInt64) -> Void)?
    private let responseIsComplete: (@Sendable () -> Bool)?
    private let onResponseHeaders: (@Sendable (HTTPURLResponse) -> Void)?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<MCPHTTPResponse, any Error>?
    private var deadline: DispatchWorkItem?
    private var cancelled = false
    private var failure: (any Error)?
    private var response: HTTPURLResponse?
    private var redirects = 0
    private var body = Data()
    private var eventStream: MCPServerEventStream?
    private var finishedAfterResponse = false
    private var streamEndReported = false

    init(endpoint: URL, maximumBytes: Int, timeout: TimeInterval, allowRedirects: Bool, method: String,
         onEvent: (@Sendable (Data) throws -> Void)? = nil, authority: MCPReplyAuthority? = nil,
         onSessionExpired: (@Sendable () -> Void)? = nil,
         onStreamEvent: (@Sendable (Data?, String?) throws -> Void)? = nil,
         onTypedStreamEvent: (@Sendable (Data?, String?, String) throws -> Void)? = nil,
         onStreamRetry: (@Sendable (UInt64) -> Void)? = nil,
         onStreamConnected: (@Sendable () -> Void)? = nil,
         onStreamEnded: (@Sendable () -> Void)? = nil,
         onResponseEvent: (@Sendable (Data?, String?) throws -> Void)? = nil,
         onResponseRetry: (@Sendable (UInt64) -> Void)? = nil,
         responseIsComplete: (@Sendable () -> Bool)? = nil,
         onResponseHeaders: (@Sendable (HTTPURLResponse) -> Void)? = nil) {
        self.endpoint = endpoint; self.maximumBytes = maximumBytes; self.timeout = timeout
        self.allowRedirects = allowRedirects; self.method = method; self.onEvent = onEvent; self.authority = authority
        self.onSessionExpired = onSessionExpired
        self.onStreamEvent = onStreamEvent; self.onTypedStreamEvent = onTypedStreamEvent; self.onStreamRetry = onStreamRetry
        self.onStreamConnected = onStreamConnected
        self.onStreamEnded = onStreamEnded
        self.onResponseEvent = onResponseEvent; self.onResponseRetry = onResponseRetry
        self.responseIsComplete = responseIsComplete
        self.onResponseHeaders = onResponseHeaders
    }

    func perform(_ request: URLRequest, in session: URLSession) async throws -> MCPHTTPResponse {
        guard timeout.isFinite, timeout > 0, maximumBytes > 0 else { throw MCPError.timeout }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                let task = session.dataTask(with: request)
                task.delegate = self
                self.task = task; self.continuation = continuation
                let timer = onStreamEvent == nil && onTypedStreamEvent == nil ? DispatchWorkItem { [weak self] in self?.expire() } : nil
                deadline = timer
                lock.unlock()
                if let timer { DispatchQueue.global().asyncAfter(deadline: .now() + min(timeout, 31_536_000), execute: timer) }
                do {
                    try (authority ?? MCPReplyAuthority()).commit {
                        lock.lock(); let wasCancelled = cancelled; lock.unlock()
                        guard !wasCancelled else { throw CancellationError() }
                        task.resume()
                    }
                } catch {
                    lock.lock()
                    let pending = self.continuation, deadline = self.deadline
                    self.continuation = nil; self.task = nil; self.deadline = nil
                    lock.unlock()
                    deadline?.cancel(); task.cancel()
                    pending?.resume(throwing: error)
                }
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock()
            self.reportStreamEnd()
            task?.cancel()
        }
    }

    private func reportStreamEnd() {
        lock.lock()
        guard !streamEndReported else { lock.unlock(); return }
        streamEndReported = true; let callback = onStreamEnded
        lock.unlock(); callback?()
    }

    private func expire() {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        if failure == nil { failure = MCPError.timeout }
        let task = self.task
        lock.unlock(); task?.cancel()
    }

    private func fail(_ error: any Error) {
        lock.lock(); if failure == nil { failure = error }; lock.unlock()
    }

    /// Available after a transfer ends, including an interrupted SSE response.
    func receivedResponse() -> HTTPURLResponse? {
        lock.lock(); defer { lock.unlock() }; return response
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); redirects += 1; let count = redirects; lock.unlock()
        guard allowRedirects, count <= 5, let target = request.url,
              MCPServerConfig.isSecureEndpoint(target), MCPHTTPTransport.sameOrigin(endpoint, target),
              request.httpMethod?.uppercased() == method else {
            fail(MCPError.unsafeRedirect); completionHandler(nil); task.cancel(); return
        }
        lock.lock(); let stopped = cancelled || failure != nil; lock.unlock()
        guard !stopped else { completionHandler(nil); task.cancel(); return }
        do { try (authority ?? MCPReplyAuthority()).commit { completionHandler(request) } }
        catch {
            fail(MCPError.unavailable("MCP authorization changed after the request started. Its remote outcome may be unknown; check before retrying."))
            completionHandler(nil); task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              MCPServerConfig.isSecureEndpoint(url), MCPHTTPTransport.sameOrigin(endpoint, url),
              (allowRedirects || url == endpoint) else {
            fail(MCPError.unsafeRedirect); completionHandler(.cancel); return
        }
        if http.statusCode == 404, let onSessionExpired {
            onSessionExpired()
            fail(MCPError.http(status: 404)); completionHandler(.cancel); return
        }
        let isStreaming = onStreamEvent != nil || onTypedStreamEvent != nil
        if isStreaming {
            if http.statusCode == 401 {
                fail(MCPHTTPStandaloneUnauthorized(endpoint: url)); completionHandler(.cancel); return
            }
            guard (200..<300).contains(http.statusCode) else {
                fail(MCPError.http(status: http.statusCode)); completionHandler(.cancel); return
            }
            guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true else {
                fail(MCPError.invalidContentType(http.value(forHTTPHeaderField: "Content-Type") ?? "")); completionHandler(.cancel); return
            }
        }
        guard isStreaming || http.expectedContentLength <= Int64(maximumBytes) else {
            fail(MCPError.outputLimitExceeded); completionHandler(.cancel); return
        }
        lock.lock()
        guard !cancelled, failure == nil, !streamEndReported else {
            lock.unlock(); completionHandler(.cancel); return
        }
        self.response = http
        if (200..<300).contains(http.statusCode),
           http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("text/event-stream") == true {
            eventStream = MCPServerEventStream(maximumEventBytes: isStreaming ? maximumBytes : nil)
        }
        lock.unlock()
        onResponseHeaders?(http)
        // Availability uses attempt IDs, so a cancellation reported between
        // unlocking and this callback makes a late connection harmless.
        if isStreaming { onStreamConnected?() }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let active = failure == nil && !cancelled
        let isStreaming = onStreamEvent != nil || onTypedStreamEvent != nil
        let fits = isStreaming || data.count <= maximumBytes - body.count
        if active && fits {
            if !isStreaming { body.append(data) }
            do {
                if let onTypedStreamEvent {
                    try eventStream?.appendWithEventType(data, onEvent: onTypedStreamEvent, onRetry: { self.onStreamRetry?($0) })
                } else if let onStreamEvent {
                    try eventStream?.appendWithMetadata(data, onEvent: onStreamEvent, onRetry: { self.onStreamRetry?($0) })
                } else if let onResponseEvent {
                    try eventStream?.appendWithMetadata(data, onEvent: onResponseEvent, onRetry: { self.onResponseRetry?($0) })
                } else {
                    try eventStream?.append(data) {
                        if let onEvent { try onEvent($0) }
                        else { _ = try MCPHTTPTransport.isSSENotification($0) }
                    }
                }
            } catch { failure = error }
        }
        if active && !fits { failure = MCPError.outputLimitExceeded }
        let failed = failure != nil
        let completed = active && fits && !failed && (responseIsComplete?() ?? false)
        if completed { finishedAfterResponse = true }
        lock.unlock()
        if !active || !fits || failed || completed { reportStreamEnd(); dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        reportStreamEnd()
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil; self.task = nil
        let deadline = self.deadline; self.deadline = nil
        let wasCancelled = cancelled, failure = self.failure, response = self.response, body = self.body
        let finishedAfterResponse = self.finishedAfterResponse
        lock.unlock()
        deadline?.cancel()
        guard let continuation else { return }
        if wasCancelled { continuation.resume(throwing: CancellationError()) }
        else if let failure { continuation.resume(throwing: failure) }
        else if finishedAfterResponse, let response { continuation.resume(returning: .init(data: body, response: response)) }
        else if let error { continuation.resume(throwing: error) }
        else if let response { continuation.resume(returning: .init(data: body, response: response)) }
        else { continuation.resume(throwing: MCPError.unavailable("MCP returned a non-HTTP response.")) }
    }
}
