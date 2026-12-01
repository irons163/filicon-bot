import Darwin
import Foundation

public typealias FeedLoader = @Sendable (URL) async throws -> (Data, URLResponse)
public typealias ArtifactDownloader = @Sendable (URL) async throws -> (URL, URLResponse)
typealias UpdateDownloadProgress = @Sendable (Int) async throws -> Void

enum UpdateURLPolicy {
    static func permits(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
            && url.user == nil && url.password == nil
    }
}

private final class UpdateRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // GitHub's stable route legitimately redirects to another HTTPS host.
        completionHandler(UpdateURLPolicy.permits(request.url) ? request : nil)
    }
}

final class UpdateOperation: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false

    func revoke() { lock.withLock { revoked = true } }

    func checkActive() throws { try commit {} }

    func commit(_ action: () throws -> Void) throws {
        try lock.withLock {
            guard !revoked else { throw CancellationError() }
            try Task.checkCancellation()
            try action()
        }
    }
}

public actor UpdateService {
    private static let stagedMetadataName = "staged-update.json"
    private static let maximumStagedMetadataBytes = 64 * 1024
    private static let maximumFeedBytes = 1024 * 1024
    private static let feedSession = makeSession(requestTimeout: 15, resourceTimeout: 30)
    private static let artifactSession = makeSession(requestTimeout: 60, resourceTimeout: 15 * 60)
    private let feedLoader: FeedLoader
    private let artifactDownloader: ArtifactDownloader?
    private let fileManager: FileManager
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(
        feedLoader: @escaping FeedLoader = UpdateService.liveFeedLoader,
        artifactDownloader: ArtifactDownloader? = nil,
        fileManager: FileManager = .default
    ) {
        self.feedLoader = feedLoader
        self.artifactDownloader = artifactDownloader
        self.fileManager = fileManager
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    public func fetchFeed(from url: URL, channel: UpdateChannel) async throws -> UpdateFeed {
        try Self.requireHTTPS(url)
        let (data, response) = try await feedLoader(url)
        try Self.validate(response: response)
        guard data.count <= Self.maximumFeedBytes else { throw UpdateError.feedTooLarge }
        let feed = try decoder.decode(UpdateFeed.self, from: data)
        guard feed.schemaVersion == 1 else { throw UpdateError.invalidFeedSchema(feed.schemaVersion) }
        guard feed.channel == channel else { throw UpdateError.channelMismatch }
        for release in feed.releases { try Self.requireHTTPS(release.artifact.url) }
        return feed
    }

    public func downloadAndStage(
        _ release: UpdateRelease,
        in stagingRoot: URL,
        signaturePolicy: SignaturePolicy = .disabled,
        now: Date = Date()
    ) async throws -> StagedUpdate {
        try await downloadAndStage(release, in: stagingRoot, signaturePolicy: signaturePolicy, now: now, operation: nil)
    }

    func downloadAndStage(
        _ release: UpdateRelease,
        in stagingRoot: URL,
        signaturePolicy: SignaturePolicy,
        now: Date = Date(),
        operation: UpdateOperation?,
        progress: UpdateDownloadProgress? = nil
    ) async throws -> StagedUpdate {
        // Validate before any network or filesystem side effect, including
        // calls made directly without first passing through UpdateSelector.
        let releaseDirectory = try Self.stagingDirectory(for: release, in: stagingRoot)
        let name = try Self.artifactFilename(for: release)
        try ArtifactVerifier.validateMetadata(for: release.artifact, signaturePolicy: signaturePolicy)
        try Task.checkCancellation()
        try operation?.checkActive()

        let pending = try PendingUpdateDownload.reserve(in: stagingRoot, fileManager: fileManager)
        let pendingDirectory = pending.directory
        defer {
            withExtendedLifetime(pending) {
                try? fileManager.removeItem(at: pendingDirectory)
            }
        }

        let artifactURL = pendingDirectory.appendingPathComponent(name)
        if let artifactDownloader {
            let (temporaryDownload, response) = try await artifactDownloader(release.artifact.url)
            try Task.checkCancellation()
            try operation?.checkActive()
            try Self.validateFullArtifactResponse(response)
            try ArtifactVerifier.verifySize(file: temporaryDownload, expected: release.artifact.size)
            try fileManager.copyItem(at: temporaryDownload, to: artifactURL)
            try await progress?(100)
        } else {
            try await Self.streamArtifact(from: release.artifact.url, to: artifactURL, expectedSize: release.artifact.size,
                                          session: Self.artifactSession, operation: operation, progress: progress)
        }
        try Task.checkCancellation()
        try operation?.checkActive()
        try ArtifactVerifier.verify(file: artifactURL, artifact: release.artifact, signaturePolicy: signaturePolicy)
        let staged = StagedUpdate(release: release, artifactPath: name, stagedAt: now)
        let metadata = try encoder.encode(staged)
        let metadataURL = pendingDirectory.appendingPathComponent(Self.stagedMetadataName)
        try metadata.write(to: metadataURL, options: .atomic)

        // Both directories are siblings on the same filesystem. A failed
        // swap leaves the previous verified artifact and metadata together.
        func commit() throws {
            try Task.checkCancellation()
            if renamex_np(pendingDirectory.path, releaseDirectory.path, UInt32(RENAME_EXCL)) != 0 {
                if errno != EEXIST || renamex_np(pendingDirectory.path, releaseDirectory.path, UInt32(RENAME_SWAP)) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        try PendingUpdateDownload.withRootLock(in: stagingRoot) { _ in
            if let operation { try operation.commit(commit) } else { try commit() }
        }
        return staged
    }

    func recoverDownloads(in root: URL, installed: InstalledVersion) {
        PendingUpdateDownload.recover(in: root, fileManager: fileManager)
        guard installed.build > 0, let installedVersion = try? ReleaseVersion(installed.version) else { return }
        try? PendingUpdateDownload.withRootLock(in: root) { _ in
            let directories = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                                   options: [.skipsHiddenFiles])
            for directory in directories {
                // A complete staged download owns a canonical directory with
                // exactly the manifest and its archive.
                guard let local = try? readStagedMetadata(in: directory),
                      let version = try? ReleaseVersion(local.release.version),
                      (version, local.release.build) <= (installedVersion, installed.build),
                      let canonical = try? Self.stagingDirectory(for: local.release, in: root),
                      directory.lastPathComponent == canonical.lastPathComponent,
                      let name = try? Self.artifactFilename(for: local.release),
                      local.artifactPath == name,
                      let contents = try? fileManager.contentsOfDirectory(atPath: directory.path),
                      contents.count == 2, Set(contents) == [Self.stagedMetadataName, name] else { continue }
                let artifact = directory.appending(path: name)
                guard let values = try? artifact.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true, values.isSymbolicLink == false,
                      let size = values.fileSize, size > 0, Int64(size) == local.release.artifact.size else { continue }
                try? fileManager.removeItem(at: directory)
            }
        }
    }

    // Only a release returned by the current feed can admit a cached download.
    // The metadata is local and the artifact must pass the current trust policy.
    func verifiedStagedUpdate(
        for release: UpdateRelease,
        in stagingRoot: URL,
        signaturePolicy: SignaturePolicy
    ) throws -> (StagedUpdate, URL)? {
        let directory = try Self.stagingDirectory(for: release, in: stagingRoot)
        let name = try Self.artifactFilename(for: release)
        let artifactURL = directory.appending(path: name)
        guard let local = try readStagedMetadata(in: directory), local.artifactPath == name,
              local.release.version == release.version, local.release.build == release.build,
              local.release.artifact == release.artifact else { return nil }
        let artifactValues = try artifactURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard artifactValues.isRegularFile == true, artifactValues.isSymbolicLink == false else { return nil }
        try ArtifactVerifier.verify(file: artifactURL, artifact: release.artifact, signaturePolicy: signaturePolicy)
        return (StagedUpdate(release: release, artifactPath: name, stagedAt: local.stagedAt), directory)
    }

    private func readStagedMetadata(in directory: URL) throws -> StagedUpdate? {
        let metadata = directory.appending(path: Self.stagedMetadataName)
        guard fileManager.fileExists(atPath: metadata.path) else { return nil }
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink == false else { return nil }
        let values = try metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size <= Self.maximumStagedMetadataBytes else { return nil }
        return try decoder.decode(StagedUpdate.self, from: Data(contentsOf: metadata))
    }

    nonisolated static func stagingDirectory(for release: UpdateRelease, in root: URL) throws -> URL {
        _ = try ReleaseVersion(release.version)
        guard release.build > 0 else { throw UpdateError.invalidArtifactName }
        return root.appending(path: "\(release.version)-\(release.build)", directoryHint: .isDirectory)
    }

    private static func artifactFilename(for release: UpdateRelease) throws -> String {
        try requireHTTPS(release.artifact.url)
        let name = release.artifact.url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              name.lowercased() != stagedMetadataName else { throw UpdateError.invalidArtifactName }
        return name
    }

    nonisolated public static func liveFeedLoader(_ url: URL) async throws -> (Data, URLResponse) {
        try requireHTTPS(url)
        let (bytes, response) = try await feedSession.bytes(from: url)
        defer { bytes.task.cancel() }
        try validate(response: response)
        guard response.expectedContentLength <= Int64(maximumFeedBytes) else { throw UpdateError.feedTooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumFeedBytes else { throw UpdateError.feedTooLarge }
            data.append(byte)
        }
        return (data, response)
    }

    /// The caller owns the returned temporary file.
    nonisolated public static func liveArtifactDownloader(_ url: URL) async throws -> (URL, URLResponse) {
        let destination = FileManager.default.temporaryDirectory.appending(path: "filicon-update-\(UUID().uuidString)")
        let response = try await streamArtifact(from: url, to: destination, expectedSize: nil, session: artifactSession)
        return (destination, response)
    }

    @discardableResult
    nonisolated static func streamArtifact(
        from url: URL, to destination: URL, expectedSize: Int64?, session: URLSession,
        operation: UpdateOperation? = nil, progress: UpdateDownloadProgress? = nil
    ) async throws -> HTTPURLResponse {
        try requireHTTPS(url)
        if let expectedSize { try ArtifactVerifier.validateSize(expectedSize) }
        let limit = expectedSize ?? ArtifactVerifier.maximumArchiveBytes
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try Task.checkCancellation()
        try operation?.checkActive()
        let http = try validateFullArtifactResponse(response)
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        if encoding == nil || encoding == "identity" {
            let declared = http.expectedContentLength
            if let expectedSize, declared >= 0, declared != expectedSize {
                throw UpdateError.sizeMismatch(expected: expectedSize, actual: declared)
            }
            guard declared <= limit else { throw UpdateError.artifactTooLarge }
        }

        let descriptor = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var completed = false
        defer {
            if !completed {
                try? file.close()
                try? FileManager.default.removeItem(at: destination)
            }
        }

        let chunkSize = 64 * 1024
        var chunk = Data(capacity: chunkSize)
        var received: Int64 = 0
        var reportedPercent = 0
        if expectedSize != nil { try await progress?(0) }
        for try await byte in bytes {
            guard received < limit else {
                if let expectedSize { throw UpdateError.sizeMismatch(expected: expectedSize, actual: received + 1) }
                throw UpdateError.artifactTooLarge
            }
            chunk.append(byte)
            received += 1
            if chunk.count == chunkSize {
                try Task.checkCancellation()
                try operation?.checkActive()
                try file.write(contentsOf: chunk)
                chunk.removeAll(keepingCapacity: true)
                if let expectedSize, let progress {
                    // Limit updates to five-point steps so the UI can keep up.
                    let percent = Int(received * 100 / expectedSize)
                    if percent < 100 && percent >= reportedPercent + 5 {
                        reportedPercent = percent
                        try await progress(percent)
                    }
                }
            }
        }
        try Task.checkCancellation()
        try operation?.checkActive()
        if let expectedSize, received != expectedSize {
            throw UpdateError.sizeMismatch(expected: expectedSize, actual: received)
        }
        guard received > 0 else { throw UpdateError.invalidArtifactSize }
        if !chunk.isEmpty { try file.write(contentsOf: chunk) }
        try file.close()
        if expectedSize != nil { try await progress?(100) }
        completed = true
        return http
    }

    private static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: UpdateRedirectDelegate(), delegateQueue: nil)
    }

    private static func requireHTTPS(_ url: URL) throws {
        guard UpdateURLPolicy.permits(url) else { throw UpdateError.insecureURL }
    }

    @discardableResult
    private static func validate(response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw UpdateError.responseNotHTTP }
        guard UpdateURLPolicy.permits(http.url) else { throw UpdateError.insecureURL }
        guard (200..<300).contains(http.statusCode) else { throw UpdateError.invalidHTTPStatus(http.statusCode) }
        return http
    }

    @discardableResult
    private static func validateFullArtifactResponse(_ response: URLResponse) throws -> HTTPURLResponse {
        let http = try validate(response: response)
        // An update must come from a complete response, not a range request.
        guard http.statusCode == 200 else { throw UpdateError.invalidHTTPStatus(http.statusCode) }
        return http
    }
}

public struct UpdateInstallPlan: Codable, Equatable, Sendable {
    public var stagedArtifact: URL
    public var expectedBundleIdentifier: String
    public var targetApplication: URL
    public var relaunchAfterInstall: Bool

    public init(stagedArtifact: URL, expectedBundleIdentifier: String, targetApplication: URL, relaunchAfterInstall: Bool = true) throws {
        guard stagedArtifact.isFileURL, targetApplication.isFileURL,
              targetApplication.pathExtension == "app", !expectedBundleIdentifier.isEmpty else {
            throw UpdateError.invalidArtifactName
        }
        self.stagedArtifact = stagedArtifact
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.targetApplication = targetApplication
        self.relaunchAfterInstall = relaunchAfterInstall
    }
}
