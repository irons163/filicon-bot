import Foundation

enum MCPOAuthEndpointPolicy {
    static let tokenParameters: Set<String> = ["grant_type", "client_id", "client_secret", "code", "redirect_uri", "code_verifier", "refresh_token"]
    static func secure(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if let port = url.port, !(1...65535).contains(port) { return false }
        return true
    }

    static func sameEndpoint(_ lhs: URL, _ rhs: URL) -> Bool {
        guard secure(lhs), secure(rhs), let a = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: rhs, resolvingAgainstBaseURL: false) else { return false }
        return lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? 443) == (rhs.port ?? 443)
            && a.percentEncodedPath == b.percentEncodedPath && a.percentEncodedQuery == b.percentEncodedQuery
    }

    static func secureTokenEndpoint(_ url: URL) -> Bool {
        secure(url) && safeQuery(url, reserved: tokenParameters)
    }

    static func safeQuery(_ url: URL, reserved: Set<String>) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return (components.queryItems ?? []).allSatisfy { item in
            !reserved.contains(item.name.lowercased())
                && !item.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                && item.value?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) != true
        }
    }
}

/// Per-task delegate keeps token exchange bounded even for injected sessions.
final class MCPOAuthTokenTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let endpoint: URL
    private let maximumBytes: Int
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<MCPOAuthHTTPResponse, any Error>?
    private var deadline: DispatchWorkItem?
    private var cancelled = false
    private var failure: (any Error)?
    private var response: HTTPURLResponse?
    private var buffer = Data()

    init(endpoint: URL, maximumBytes: Int, timeout: TimeInterval) {
        self.endpoint = endpoint; self.maximumBytes = maximumBytes; self.timeout = timeout
    }

    func perform(_ request: URLRequest, in session: URLSession) async throws -> MCPOAuthHTTPResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                let task = session.dataTask(with: request)
                task.delegate = self
                self.task = task; self.continuation = continuation
                let deadline = DispatchWorkItem { [weak self] in self?.expire() }
                self.deadline = deadline
                lock.unlock()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
                task.resume()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock()
            task?.cancel()
        }
    }

    private func expire() {
        lock.lock()
        guard continuation != nil else { lock.unlock(); return }
        if failure == nil { failure = MCPOAuthFlowError.transport }
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func fail(_ error: any Error) {
        lock.lock(); if failure == nil { failure = error }; lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        fail(MCPOAuthFlowError.insecureRedirect)
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              MCPOAuthEndpointPolicy.sameEndpoint(url, endpoint), !(300..<400).contains(http.statusCode) else {
            fail(MCPOAuthFlowError.insecureRedirect); completionHandler(.cancel); return
        }
        guard http.expectedContentLength <= Int64(maximumBytes) else {
            fail(MCPOAuthFlowError.responseTooLarge); completionHandler(.cancel); return
        }
        lock.lock(); self.response = http; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let active = failure == nil && !cancelled
        let fits = data.count <= maximumBytes - buffer.count
        if active && fits { buffer.append(data) }
        if active && !fits { failure = MCPOAuthFlowError.responseTooLarge }
        lock.unlock()
        if !active || !fits { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let completion = continuation
        continuation = nil; self.task = nil
        let deadline = self.deadline; self.deadline = nil
        let wasCancelled = cancelled, savedFailure = failure, response = self.response, body = buffer
        lock.unlock()
        deadline?.cancel()
        guard let completion else { return }
        if wasCancelled { completion.resume(throwing: CancellationError()) }
        else if let savedFailure { completion.resume(throwing: savedFailure) }
        else if let error { completion.resume(throwing: error) }
        else if let response, let url = response.url {
            completion.resume(returning: .init(statusCode: response.statusCode, finalURL: url, body: body))
        } else { completion.resume(throwing: MCPOAuthFlowError.transport) }
    }
}
