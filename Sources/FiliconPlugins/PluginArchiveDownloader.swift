import Darwin
import Foundation

/// Streams a catalog artifact into a private, uniquely named directory.
/// No cookies or stored URL credentials are used for the request.
public struct PluginArchiveDownloader: @unchecked Sendable {
    private let configuration: URLSessionConfiguration
    private let maximumBytes: Int64
    private let stagingRoot: URL

    public init() {
        configuration = .ephemeral
        maximumBytes = pluginArchiveMaximumBytes
        stagingRoot = FileManager.default.temporaryDirectory
    }

    init(configuration: URLSessionConfiguration, maximumBytes: Int64, stagingRoot: URL) {
        self.configuration = configuration
        self.maximumBytes = maximumBytes
        self.stagingRoot = stagingRoot
    }

    public func withArchive<T: Sendable>(from url: URL, operation: @Sendable (URL) async throws -> T) async throws -> T {
        guard Self.isSafeURL(url), maximumBytes > 0 else { throw PluginError.malformedCatalog }
        let lower = url.lastPathComponent.lowercased()
        let suffix: String
        if lower.hasSuffix(".zip") { suffix = ".zip" }
        else if lower.hasSuffix(".tar.gz") { suffix = ".tar.gz" }
        else if lower.hasSuffix(".tgz") { suffix = ".tgz" }
        else { throw PluginError.invalidManifest("only .zip, .tar.gz, and .tgz plugin archives are supported") }
        try Task.checkCancellation()
        let manager = FileManager.default
        let directory = stagingRoot.appending(path: "FiliconPluginDownload-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(directory.path, 0o700) == 0 else { throw PluginError.invalidManifest("cannot create download directory") }
        defer { try? manager.removeItem(at: directory) }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw PluginError.invalidManifest("download directory is unsafe") }
        defer { close(directoryFD) }
        let name = "archive\(suffix)"
        let fd = openat(directoryFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PluginError.invalidManifest("cannot create archive download") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let delegate = DownloadDelegate(file: file, maximumBytes: maximumBytes)
        let settings = configuration.copy() as! URLSessionConfiguration
        settings.httpCookieStorage = nil
        settings.httpShouldSetCookies = false
        settings.urlCredentialStorage = nil
        settings.urlCache = nil
        settings.requestCachePolicy = .reloadIgnoringLocalCacheData
        settings.timeoutIntervalForResource = 300
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: settings, delegate: delegate, delegateQueue: queue)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.httpShouldHandleCookies = false
        try await delegate.perform(request, in: session)
        try Task.checkCancellation()
        try file.synchronize()
        try file.close()
        return try await operation(directory.appending(path: name))
    }

    fileprivate static func isSafeURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
    }
}

private final class DownloadDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let file: FileHandle
    private let maximumBytes: Int64
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var failure: (any Error)?
    private var bytes: Int64 = 0
    private var receivedResponse = false
    private var redirects = 0

    init(file: FileHandle, maximumBytes: Int64) { self.file = file; self.maximumBytes = maximumBytes }

    func perform(_ request: URLRequest, in session: URLSession) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                guard !cancelled else { lock.unlock(); continuation.resume(throwing: CancellationError()); return }
                let task = session.dataTask(with: request)
                self.continuation = continuation; self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock()
            task?.cancel()
        }
    }

    private func recordFailure(_ error: any Error) {
        lock.lock(); if failure == nil { failure = error }; lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); redirects += 1; let allowedCount = redirects <= 5; lock.unlock()
        guard allowedCount, let destination = request.url, PluginArchiveDownloader.isSafeURL(destination) else {
            recordFailure(PluginError.malformedCatalog); completionHandler(nil); return
        }
        var clean = request
        clean.setValue(nil, forHTTPHeaderField: "Authorization")
        clean.setValue(nil, forHTTPHeaderField: "Cookie")
        clean.httpShouldHandleCookies = false
        completionHandler(clean)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, let url = http.url,
              PluginArchiveDownloader.isSafeURL(url), (200..<300).contains(http.statusCode) else {
            recordFailure(PluginError.malformedCatalog); completionHandler(.cancel); return
        }
        guard http.expectedContentLength <= maximumBytes else {
            recordFailure(PluginError.archiveTooLarge); completionHandler(.cancel); return
        }
        lock.lock(); receivedResponse = true; lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let alreadyFailed = failure != nil || cancelled
        let fits = Int64(data.count) <= maximumBytes - bytes
        if !alreadyFailed && fits { bytes += Int64(data.count) }
        lock.unlock()
        guard !alreadyFailed else { dataTask.cancel(); return }
        guard fits else { recordFailure(PluginError.archiveTooLarge); dataTask.cancel(); return }
        do { try file.write(contentsOf: data) }
        catch { recordFailure(error); dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let completion = continuation
        continuation = nil; self.task = nil
        let wasCancelled = cancelled, savedFailure = failure, validResponse = receivedResponse
        lock.unlock()
        guard let completion else { return }
        if wasCancelled { completion.resume(throwing: CancellationError()) }
        else if let savedFailure { completion.resume(throwing: savedFailure) }
        else if let error { completion.resume(throwing: error) }
        else if !validResponse { completion.resume(throwing: PluginError.malformedCatalog) }
        else { completion.resume() }
    }
}
