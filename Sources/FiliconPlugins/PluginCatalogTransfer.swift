import Foundation

enum PluginCatalogURLPolicy {
    static func valid(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        if let port = url.port, !(1...65535).contains(port) { return false }
        return true
    }

    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        valid(lhs) && valid(rhs) && lhs.host?.lowercased() == rhs.host?.lowercased()
            && (lhs.port ?? 443) == (rhs.port ?? 443)
    }
}

/// Per-task delegate so the bounds and redirect policy also apply when a
/// caller supplies its own URLSession. The session itself remains reusable.
final class PluginCatalogTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let origin: URL
    private let maximumBytes: Int
    private let timeout: TimeInterval
    private let authorization: String?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<Data, any Error>?
    private var deadline: DispatchWorkItem?
    private var cancelled = false
    private var failure: (any Error)?
    private var responseReceived = false
    private var redirects = 0
    private var buffer = Data()

    init(origin: URL, maximumBytes: Int, timeout: TimeInterval, authorization: String?) {
        self.origin = origin; self.maximumBytes = maximumBytes; self.timeout = timeout; self.authorization = authorization
    }

    func perform(_ request: URLRequest, in session: URLSession) async throws -> Data {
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
        if failure == nil { failure = URLError(.timedOut) }
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func fail(_ error: any Error) {
        lock.lock(); if failure == nil { failure = error }; lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); redirects += 1; let permittedCount = redirects <= 5; lock.unlock()
        guard permittedCount, let target = request.url, PluginCatalogURLPolicy.sameOrigin(origin, target) else {
            fail(PluginError.malformedCatalog); completionHandler(nil); task.cancel(); return
        }
        var safeRequest = request
        safeRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        safeRequest.setValue(nil, forHTTPHeaderField: "Cookie")
        safeRequest.httpShouldHandleCookies = false
        completionHandler(safeRequest)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              PluginCatalogURLPolicy.sameOrigin(origin, url), (200..<300).contains(http.statusCode),
              http.expectedContentLength <= Int64(maximumBytes) else {
            fail(PluginError.malformedCatalog); completionHandler(.cancel); return
        }
        lock.lock(); responseReceived = true; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let active = failure == nil && !cancelled
        let fits = data.count <= maximumBytes - buffer.count
        if active && fits { buffer.append(data) }
        if active && !fits { failure = PluginError.malformedCatalog }
        lock.unlock()
        if !active || !fits { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let completion = continuation
        continuation = nil; self.task = nil
        let timeout = deadline; deadline = nil
        let wasCancelled = cancelled, savedFailure = failure, gotResponse = responseReceived, result = buffer
        lock.unlock()
        timeout?.cancel()
        guard let completion else { return }
        if wasCancelled { completion.resume(throwing: CancellationError()) }
        else if let savedFailure { completion.resume(throwing: savedFailure) }
        else if let error { completion.resume(throwing: error) }
        else if !gotResponse { completion.resume(throwing: PluginError.malformedCatalog) }
        else { completion.resume(returning: result) }
    }
}
