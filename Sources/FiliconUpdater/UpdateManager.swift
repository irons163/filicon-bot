import Foundation

public struct UpdateConfiguration: Codable, Equatable, Sendable {
    public var channel: UpdateChannel
    public var feedURL: URL
    public var automaticallyChecks: Bool
    public var automaticallyDownloads: Bool
    public var requiresSignature: Bool
    public var trustedEd25519PublicKey: Data?
    public var minimumRequiredVersion: String?

    public init(
        channel: UpdateChannel = .stable,
        feedURL: URL,
        automaticallyChecks: Bool = true,
        automaticallyDownloads: Bool = false,
        requiresSignature: Bool = true,
        trustedEd25519PublicKey: Data? = nil,
        minimumRequiredVersion: String? = nil
    ) throws {
        guard UpdateURLPolicy.permits(feedURL) else {
            throw UpdateError.insecureURL
        }
        if requiresSignature, trustedEd25519PublicKey == nil {
            throw UpdateError.invalidPublicKey
        }
        self.channel = channel
        self.feedURL = feedURL
        self.automaticallyChecks = automaticallyChecks
        self.automaticallyDownloads = automaticallyDownloads
        self.requiresSignature = requiresSignature
        self.trustedEd25519PublicKey = trustedEd25519PublicKey
        self.minimumRequiredVersion = minimumRequiredVersion
    }

    public var signaturePolicy: SignaturePolicy {
        guard let key = trustedEd25519PublicKey else { return .disabled }
        return requiresSignature ? .required(publicKey: key) : .ifPresent(publicKey: key)
    }

    public func sharesTrust(with other: Self?) -> Bool {
        guard let other else { return false }
        return channel == other.channel && feedURL == other.feedURL
            && requiresSignature == other.requiresSignature && trustedEd25519PublicKey == other.trustedEd25519PublicKey
    }

    public func sharesReleasePolicy(with other: Self?) -> Bool {
        sharesTrust(with: other) && minimumRequiredVersion == other?.minimumRequiredVersion
    }

    func permitsRelease(_ release: UpdateRelease) -> Bool {
        UpdateRequirementEvaluator.permitsCandidate(
            version: release.version, minimumRequiredVersion: minimumRequiredVersion
        )
    }
}

public enum UpdateConnectionPhase: Equatable, Sendable {
    case checking
    case downloading(UpdateRelease)
}

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAt: Date)
    case requiredUpdateUnavailable(checkedAt: Date)
    case incompatibleSystem(checkedAt: Date, minimumVersion: String)
    case available(UpdateRelease)
    case downloading(UpdateRelease, percent: Int? = nil)
    case staged(StagedUpdate, directory: URL)
    case installBlocked(StagedUpdate, directory: URL, reason: UpdateInstallBlock)
    case installing(StagedUpdate)
    case connectionUnavailable(UpdateConnectionPhase)
    case failed(String)

    public var downloadableRelease: UpdateRelease? {
        switch self {
        case .available(let release), .connectionUnavailable(.downloading(let release)):
            return release
        default:
            return nil
        }
    }

    public var downloadProgressPercent: Int? {
        guard case .downloading(_, let percent) = self else { return nil }
        return percent
    }

    public var stagedInstallation: (update: StagedUpdate, directory: URL)? {
        switch self {
        case .staged(let update, let directory), .installBlocked(let update, let directory, _):
            return (update, directory)
        default: return nil
        }
    }
}

public protocol UpdateSleeping: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct ContinuousUpdateSleeper: UpdateSleeping {
    public init() {}
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

public actor UpdateManager {
    public typealias StateObserver = @Sendable (UpdateState) async -> Void

    private let service: UpdateService
    private let stagingRoot: URL
    private let schedule: UpdateCheckSchedule
    private let sleeper: any UpdateSleeping
    private let randomUnit: @Sendable () -> Double
    private var state: UpdateState = .idle
    private var periodicTask: Task<Void, Never>?
    private var configuration: UpdateConfiguration?
    private var followsConfiguredSchedule = false
    private var activeOperation: UpdateOperation?

    public init(
        service: UpdateService = UpdateService(),
        stagingRoot: URL,
        schedule: UpdateCheckSchedule = UpdateCheckSchedule(),
        sleeper: any UpdateSleeping = ContinuousUpdateSleeper(),
        randomUnit: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.service = service
        self.stagingRoot = stagingRoot
        self.schedule = schedule
        self.sleeper = sleeper
        self.randomUnit = randomUnit
    }

    deinit { periodicTask?.cancel() }

    public func snapshot() -> UpdateState { state }

    @discardableResult
    public func check(
        configuration: UpdateConfiguration,
        installed: InstalledVersion,
        systemVersion: String,
        now: Date = Date(),
        observer: StateObserver? = nil
    ) async -> UpdateState {
        guard let operation = beginOperation(configuration) else { return state }
        var previous = state
        defer { finishOperation(operation) }
        do {
            await transition(.checking, observer: observer)
            try checkOperation(operation)
            await service.recoverDownloads(in: stagingRoot, installed: installed)
            try checkOperation(operation)
            let feed = try await service.fetchFeed(from: configuration.feedURL, channel: configuration.channel)
            try checkOperation(operation)
            let selection = try UpdateSelector.selection(
                in: feed,
                channel: configuration.channel,
                installed: installed,
                systemVersion: systemVersion,
                minimumRequiredVersion: configuration.minimumRequiredVersion
            )
            guard let release = selection.release else {
                if let minimum = selection.requiredSystemVersion {
                    await transition(.incompatibleSystem(checkedAt: now, minimumVersion: minimum), observer: observer)
                    return state
                }
                let required = UpdateRequirementEvaluator.isBelowMinimum(
                    installedVersion: installed.version, minimumRequiredVersion: configuration.minimumRequiredVersion
                )
                await transition(
                    required ? .requiredUpdateUnavailable(checkedAt: now) : .upToDate(checkedAt: now),
                    observer: observer
                )
                return state
            }
            try ArtifactVerifier.validateMetadata(for: release.artifact, signaturePolicy: configuration.signaturePolicy)
            let cached = try? await service.verifiedStagedUpdate(for: release, in: stagingRoot,
                                                               signaturePolicy: configuration.signaturePolicy)
            try checkOperation(operation)
            if let (staged, directory) = cached {
                await transition(.staged(staged, directory: directory), observer: observer)
            } else {
                // The feed responded and the cached file is absent or no
                // longer valid. Cancellation must not put it back in the UI.
                previous = .available(release)
                if configuration.automaticallyDownloads {
                    try await download(release, configuration: configuration, operation: operation, observer: observer)
                } else {
                    await transition(previous, observer: observer)
                }
            }
        } catch {
            await report(error, restoring: previous, operation: operation, observer: observer)
        }
        return state
    }

    @discardableResult
    public func stage(
        _ release: UpdateRelease,
        configuration: UpdateConfiguration,
        observer: StateObserver? = nil
    ) async -> UpdateState {
        if followsConfiguredSchedule, state.downloadableRelease != release { return state }
        guard let operation = beginOperation(configuration) else { return state }
        defer { finishOperation(operation) }
        guard configuration.permitsRelease(release) else { return state }
        let previous = state
        do {
            try await download(release, configuration: configuration, operation: operation, observer: observer)
        } catch {
            await report(error, restoring: previous, operation: operation, observer: observer)
        }
        return state
    }

    private func download(
        _ release: UpdateRelease,
        configuration: UpdateConfiguration,
        operation: UpdateOperation,
        observer: StateObserver?
    ) async throws {
        await transition(.downloading(release), observer: observer)
        try checkOperation(operation)
        let staged = try await service.downloadAndStage(
            release, in: stagingRoot, signaturePolicy: configuration.signaturePolicy, operation: operation,
            progress: { [weak self] percent in
                guard let self else { return }
                try await self.recordDownloadProgress(percent, for: release, operation: operation, observer: observer)
            }
        )
        try checkOperation(operation)
        let directory = try UpdateService.stagingDirectory(for: release, in: stagingRoot)
        await transition(.staged(staged, directory: directory), observer: observer)
    }

    private func recordDownloadProgress(
        _ percent: Int, for release: UpdateRelease, operation: UpdateOperation, observer: StateObserver?
    ) async throws {
        try checkOperation(operation)
        await transition(.downloading(release, percent: percent), observer: observer)
    }

    public func startPeriodicChecks(
        configuration: UpdateConfiguration?,
        installed: InstalledVersion,
        systemVersion: String,
        observer: StateObserver? = nil,
        afterCheck: (@Sendable () async -> Void)? = nil
    ) async {
        stopPeriodicChecks()
        followsConfiguredSchedule = true
        let resetState = setConfiguration(configuration)
        if let configuration, configuration.automaticallyChecks {
            periodicTask = Task { [weak self, schedule, sleeper, randomUnit] in
                do { try await sleeper.sleep(for: schedule.initialDelay) }
                catch { return }
                while !Task.isCancelled {
                    guard let self else { return }
                    _ = await self.check(
                        configuration: configuration,
                        installed: installed,
                        systemVersion: systemVersion,
                        observer: observer
                    )
                    guard !Task.isCancelled else { return }
                    await afterCheck?()
                    do { try await sleeper.sleep(for: schedule.nextPeriodicDelay(randomUnit: randomUnit())) }
                    catch { return }
                }
            }
        }
        if resetState { await observer?(.idle) }
    }

    public func stopPeriodicChecks() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    private func setConfiguration(_ next: UpdateConfiguration?) -> Bool {
        let unchanged = next?.sharesReleasePolicy(with: configuration) ?? (configuration == nil)
        configuration = next
        guard !unchanged else { return false }
        activeOperation?.revoke()
        activeOperation = nil
        let wasVisible = state != .idle
        state = .idle
        return wasVisible
    }

    private func beginOperation(_ configuration: UpdateConfiguration) -> UpdateOperation? {
        guard !Task.isCancelled else { return nil }
        if !followsConfiguredSchedule { _ = setConfiguration(configuration) }
        guard configuration.sharesReleasePolicy(with: self.configuration), activeOperation == nil else { return nil }
        let operation = UpdateOperation()
        activeOperation = operation
        return operation
    }

    private func checkOperation(_ operation: UpdateOperation) throws {
        guard activeOperation === operation else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func finishOperation(_ operation: UpdateOperation) {
        if activeOperation === operation { activeOperation = nil }
    }

    private func report(_ error: Error, restoring previous: UpdateState, operation: UpdateOperation, observer: StateObserver?) async {
        guard activeOperation === operation else { return }
        if Task.isCancelled || error is CancellationError {
            await transition(previous, observer: observer)
        } else if case .staged = previous {
            await transition(previous, observer: observer)
        } else if case .downloading(let release, _) = state, Self.isRetryableTransferError(error) {
            await transition(.connectionUnavailable(.downloading(release)), observer: observer)
        } else if case .connectionUnavailable(.downloading) = previous, Self.isRetryableTransferError(error) {
            // A transient feed failure must not discard an interrupted
            // download that has already been admitted under this trust.
            await transition(previous, observer: observer)
        } else if Self.isConnectionError(error) {
            await transition(.connectionUnavailable(.checking), observer: observer)
        } else {
            await transition(.failed(Self.sanitized(error)), observer: observer)
        }
    }

    private static func isRetryableTransferError(_ error: Error) -> Bool {
        if case .invalidHTTPStatus(let status) = error as? UpdateError {
            return [408, 429, 500, 502, 503, 504].contains(status)
        }
        return isConnectionError(error)
    }

    private static func isConnectionError(_ error: Error) -> Bool {
        guard let network = error as? URLError else { return false }
        switch network.code {
        case .notConnectedToInternet, .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private func transition(_ next: UpdateState, observer: StateObserver?) async {
        state = next
        await observer?(next)
    }

    private static func sanitized(_ error: Error) -> String {
        String(error.localizedDescription.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : String($0)
        }.joined().prefix(1_000))
    }
}
