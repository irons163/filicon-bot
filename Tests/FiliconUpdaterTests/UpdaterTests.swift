import CryptoKit
import Darwin
import Foundation
import Security
import Testing
@testable import FiliconUpdater

private actor RecordingUpdateSleeper: UpdateSleeping {
    private var values: [Duration] = []

    func sleep(for duration: Duration) async throws {
        values.append(duration)
        if values.count >= 3 { throw CancellationError() }
    }

    func durations() -> [Duration] { values }
}

private actor RequirementCheckRecorder {
    private(set) var values: [(String, Bool)] = []
    func append(_ version: String, _ required: Bool) { values.append((version, required)) }
}

private actor UpdateDownloadCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

private actor UpdateProgressRecorder {
    private(set) var percentages: [Int] = []
    func record(_ percent: Int) { percentages.append(percent) }
}

private final class UpdateArchiveProtocol: URLProtocol, @unchecked Sendable {
    static let payload = Data(repeating: 41, count: 65_553)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let name = url.lastPathComponent
        let headers = name == "declared.zip" ? ["Content-Length": "9"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: name == "partial.zip" ? 206 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.payload.prefix(40_000))
        if name != "short.zip" {
            client?.urlProtocol(self, didLoad: Self.payload.dropFirst(40_000))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class PartiallyFailingBackupCleanup: FileManager, @unchecked Sendable {
    override func removeItem(at URL: URL) throws {
        if URL.lastPathComponent.contains(".backup-") {
            try super.removeItem(at: URL.appending(path: "Filicon.app/marker"))
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: URL)
    }
}

@Suite("macOS updater")
struct UpdaterTests {
    @Test func installerFailurePresentationLocalizesAndPreservesRecoveryDetails() {
        let details = "Could not restore; backup location: /tmp/Previous Filicon.app"
        let expectedTitles = [
            "en": "Filicon update failed", "zh-TW": "Filicon 更新失敗",
            "zh-CN": "Filicon 更新失败", "fr": "Échec de la mise à jour de Filicon",
            "es": "Error al actualizar Filicon", "ja": "Filicon のアップデートに失敗しました",
            "ko": "Filicon 업데이트 실패"
        ]
        for (language, title) in expectedTitles {
            let presentation = UpdateFailurePresentation(errorDescription: details, preferredLanguages: [language])
            #expect(presentation.title == title)
            #expect(!presentation.explanation.isEmpty)
            #expect(!presentation.detailsLabel.isEmpty)
            #expect(!presentation.closeButton.isEmpty)
            #expect(!presentation.copyButton.isEmpty)
            #expect(presentation.details == details)
        }
        #expect(UpdateFailurePresentation(errorDescription: details, preferredLanguages: ["de-DE"]).title == expectedTitles["en"])
        #expect(UpdateFailurePresentation(errorDescription: details, preferredLanguages: ["zh_Hant_HK"]).title == expectedTitles["zh-TW"])
    }

    @Test func relaunchFailurePresentationConfirmsInstallationInSupportedLanguages() {
        let expectedTitles = [
            "en": "Filicon was updated", "zh-TW": "Filicon 已完成更新", "zh-CN": "Filicon 已完成更新",
            "fr": "Filicon a été mis à jour", "es": "Filicon se ha actualizado",
            "ja": "Filicon のアップデートが完了しました", "ko": "Filicon 업데이트 완료"
        ]
        for (language, title) in expectedTitles {
            let details = "LaunchServices diagnostic"
            let presentation = UpdateFailurePresentation(errorDescription: details, preferredLanguages: [language],
                installationCompleted: true)
            #expect(presentation.title == title)
            #expect(!presentation.explanation.isEmpty)
            #expect(!presentation.revealButton.isEmpty)
            #expect(presentation.details == details)
        }
    }

    @Test func versionMetadataAllowsOnlyBoundedSafeIdentifiers() throws {
        #expect(try ReleaseVersion("1.2.3-rc.1+build.42") == ReleaseVersion("1.2.3-rc.1"))
        #expect(try ReleaseVersion("1.2.3+Build-123") == ReleaseVersion("1.2.3"))
        #expect(try ReleaseVersion("1.2") == ReleaseVersion("1.2.0"))
        #expect(try ReleaseVersion("0") == ReleaseVersion("0.0.0"))
        for invalid in ["1.2.3+", "1.2.3+.", "1.2.3+a..b", "1.2.3+a+b",
                        "1.2.3+build/../../victim", "1.2.3+build\\victim",
                        "1.2.3+build%2Fvictim", "1.2.3+測試", "1.2.3+" + String(repeating: "a", count: 201)] {
            #expect(throws: UpdateError.invalidVersion(invalid)) { _ = try ReleaseVersion(invalid) }
        }
    }

    @Test func versionMetadataCannotEscapeTheStagingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-version-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        // The first component exists so that the traversal is meaningful even
        // on filesystems that require each intermediate directory to exist.
        try FileManager.default.createDirectory(at: staging.appending(path: "9.0.0+known"), withIntermediateDirectories: true)
        let victim = root.appending(path: "victim-2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let sentinel = victim.appending(path: "keep.txt")
        try Data("must survive".utf8).write(to: sentinel)
        let source = root.appending(path: "signed-fixture.zip")
        let payload = Data("fixture".utf8)
        try payload.write(to: source)
        let key = Curve25519.Signing.PrivateKey()
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/file.zip")!, format: .appZip,
            sha256: try ArtifactVerifier.sha256(file: source), size: Int64(payload.count),
            ed25519Signature: try key.signature(for: payload).base64EncodedString())
        let version = "9.0.0+known/../../victim"
        let release = UpdateRelease(version: version, build: 2, publishedAt: .distantPast,
            minimumSystemVersion: "14.0", artifact: artifact)
        let downloads = UpdateDownloadCounter()
        let service = UpdateService(artifactDownloader: { url in
            await downloads.record()
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        #expect(throws: UpdateError.invalidVersion(version)) { _ = try ReleaseVersion(version) }
        #expect(throws: UpdateError.invalidVersion(version)) {
            _ = try UpdateSelector.newestUpdate(in: UpdateFeed(channel: .stable, releases: [release]),
                channel: .stable, installed: .init(version: "1.0.0", build: 1), systemVersion: "14.0")
        }
        await #expect(throws: UpdateError.invalidVersion(version)) {
            _ = try await service.downloadAndStage(release, in: staging,
                signaturePolicy: .required(publicKey: key.publicKey.rawRepresentation))
        }
        #expect(await downloads.count == 0)
        #expect(try Data(contentsOf: sentinel) == Data("must survive".utf8))
    }

    @Test func packagedUpdateConfigurationIsTheSafeDefaultWithoutUserSetup() throws {
        let key = Data((0..<32).map(UInt8.init)).base64EncodedString()
        let resolved = try #require(try UpdateConfigurationResolver.resolve(
            persistedFeedURL: nil,
            persistedPublicKeyBase64: nil,
            environment: [:],
            infoDictionary: [
                UpdateConfigurationResolver.feedURLInfoKey: "https://releases.filicon.invalid/stable.json",
                UpdateConfigurationResolver.publicKeyInfoKey: key,
            ]
        ))
        #expect(resolved.feedURL.absoluteString == "https://releases.filicon.invalid/stable.json")
        #expect(resolved.trustedEd25519PublicKey == Data((0..<32).map(UInt8.init)))
        #expect(resolved.requiresSignature)

        let environmentResolved = try #require(try UpdateConfigurationResolver.resolve(
            environment: [
                UpdateConfigurationResolver.feedURLEnvironmentKey: "https://build.filicon.invalid/nightly.json",
                UpdateConfigurationResolver.publicKeyEnvironmentKey: key,
            ],
            infoDictionary: [
                UpdateConfigurationResolver.feedURLInfoKey: "https://packaged.filicon.invalid/stable.json",
                UpdateConfigurationResolver.publicKeyInfoKey: key,
            ]
        ))
        #expect(environmentResolved.feedURL.host == "build.filicon.invalid")
        #expect(try UpdateConfigurationResolver.resolve(environment: [:], infoDictionary: [:]) == nil)
        #expect(throws: UpdateError.invalidPublicKey) {
            _ = try UpdateConfigurationResolver.resolve(
                environment: [:],
                infoDictionary: [UpdateConfigurationResolver.feedURLInfoKey: "https://updates.example/feed.json"]
            )
        }
    }

    @Test func namedPackagedFilesFollowTheSelectedTrackWhileExplicitSourcesKeepTheirURL() throws {
        let key = Data(repeating: 11, count: 32).base64EncodedString()
        let stable = "https://updates.example/path/releases/latest/download/stable.json"
        let info = [UpdateConfigurationResolver.feedURLInfoKey: stable,
                    UpdateConfigurationResolver.publicKeyInfoKey: key]
        let packaged = try UpdateConfigurationResolver.resolve(channel: .dogfood, environment: [:], infoDictionary: info)
        #expect(packaged?.feedURL.absoluteString == "https://updates.example/path/releases/latest/download/dogfood.json")
        #expect(packaged?.channel == .dogfood)

        let custom = try UpdateConfigurationResolver.resolve(channel: .dogfood, persistedFeedURL: stable,
            persistedPublicKeyBase64: key, environment: [:], infoDictionary: info)
        #expect(custom?.feedURL.absoluteString == stable)
        let unrecognized = try UpdateConfigurationResolver.resolve(channel: .dogfood, environment: [:],
            infoDictionary: [UpdateConfigurationResolver.feedURLInfoKey: "https://updates.example/catalog.json",
                             UpdateConfigurationResolver.publicKeyInfoKey: key])
        #expect(unrecognized?.feedURL.absoluteString == "https://updates.example/catalog.json")
    }

    @Test func backendRequirementRaisesScopedGatePersistsAndImmediatelyChecks() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-requirement-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BackendUpdatePolicyStore(fileURL: root.appending(path: "backend-policy.json"))
        let recorder = RequirementCheckRecorder()
        let coordinator = BackendUpdateRequirementCoordinator(store: store, installedVersion: "1.4.0") { version, required in
            await recorder.append(version, required)
        }

        let first = try await coordinator.ingest(scope: "gateway:production", minimumVersion: "1.5.0")
        #expect(first.highestMinimumVersion == "1.5.0")
        #expect(await recorder.values.count == 1)
        #expect(await recorder.values.first?.0 == "1.5.0")
        #expect(await recorder.values.first?.1 == true)

        _ = try await coordinator.ingest(scope: "gateway:production", minimumVersion: "1.3.0")
        #expect(await recorder.values.count == 1)
        let recovered = await BackendUpdatePolicyStore(fileURL: root.appending(path: "backend-policy.json")).snapshot()
        #expect(recovered.minimumVersionsByScope["gateway:production"] == "1.5.0")
        await #expect(throws: UpdateError.invalidVersion("not-semver")) {
            _ = try await coordinator.ingest(scope: "gateway:production", minimumVersion: "not-semver")
        }
    }

    @Test func recoveredScheduleStartsAtThirtySecondsAndUsesBoundedDeterministicHourlyJitter() async throws {
        let schedule = UpdateCheckSchedule()
        #expect(schedule.initialDelay == .seconds(30))
        #expect(schedule.nextPeriodicDelay(randomUnit: -1) == .seconds(60 * 60))
        #expect(schedule.nextPeriodicDelay(randomUnit: 0.5) == .seconds(60 * 60 + 150))
        #expect(schedule.nextPeriodicDelay(randomUnit: 2) == .seconds(65 * 60))

        let feedURL = URL(string: "https://updates.example/stable.json")!
        let payload = try JSONEncoder().encode(UpdateFeed(channel: .stable, releases: []))
        let service = UpdateService(feedLoader: { url in
            (payload, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let sleeper = RecordingUpdateSleeper()
        let manager = UpdateManager(
            service: service,
            stagingRoot: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            schedule: schedule,
            sleeper: sleeper,
            randomUnit: { 0.5 }
        )
        let configuration = try UpdateConfiguration(
            feedURL: feedURL, automaticallyChecks: true, requiresSignature: false
        )
        await manager.startPeriodicChecks(
            configuration: configuration,
            installed: .init(version: "1.0.0", build: 1),
            systemVersion: "14.0"
        )
        for _ in 0..<1_000 {
            if await sleeper.durations().count >= 3 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        await manager.stopPeriodicChecks()
        #expect(await sleeper.durations() == [.seconds(30), .seconds(3_750), .seconds(3_750)])
    }

    @Test func safeIdlePolicyRequiresUserAwayHostIdleNoWorkAndNormalPower() {
        let safe = UpdateIdleSnapshot(
            hasActiveWork: false, sessionActive: true, screenLocked: true,
            screensaverActive: false, systemIdleSeconds: 301, lowPowerModeEnabled: false
        )
        #expect(UpdateIdleInstallPolicy.permitsInstall(snapshot: safe, optedIn: true, updateStaged: true))
        var value = safe
        value.hasActiveWork = true
        #expect(!UpdateIdleInstallPolicy.permitsInstall(snapshot: value, optedIn: true, updateStaged: true))
        value = safe; value.screenLocked = false
        #expect(!UpdateIdleInstallPolicy.permitsInstall(snapshot: value, optedIn: true, updateStaged: true))
        value = safe; value.lowPowerModeEnabled = true
        #expect(!UpdateIdleInstallPolicy.permitsInstall(snapshot: value, optedIn: true, updateStaged: true))
        value = safe; value.systemIdleSeconds = 299
        #expect(!UpdateIdleInstallPolicy.permitsInstall(snapshot: value, optedIn: true, updateStaged: true))
        #expect(!UpdateIdleInstallPolicy.permitsInstall(snapshot: safe, optedIn: false, updateStaged: true))
    }

    @Test func minimumRequiredVersionUsesSemanticVersioningAndFailsOpenForInvalidPolicy() {
        #expect(UpdateRequirementEvaluator.isBelowMinimum(installedVersion: "1.4.9", minimumRequiredVersion: "1.5.0"))
        #expect(!UpdateRequirementEvaluator.isBelowMinimum(installedVersion: "1.5.0", minimumRequiredVersion: "1.5.0"))
        #expect(!UpdateRequirementEvaluator.isBelowMinimum(installedVersion: "1.0.0", minimumRequiredVersion: "invalid"))
    }

    @Test func semanticVersionsAndBuildNumbersSelectNewestCompatibleRelease() throws {
        let artifact = UpdateArtifact(
            url: URL(string: "https://updates.example/Filicon.zip")!,
            format: .appZip,
            sha256: String(repeating: "0", count: 64),
            size: 1
        )
        let feed = UpdateFeed(channel: .nightly, releases: [
            .init(version: "2.0.0-beta.2", build: 20, publishedAt: .distantPast, minimumSystemVersion: "14.0", artifact: artifact),
            .init(version: "1.9.0", build: 21, publishedAt: .distantPast, minimumSystemVersion: "14.0", artifact: artifact),
            .init(version: "2.0.0", build: 22, publishedAt: .distantPast, minimumSystemVersion: "15.0", artifact: artifact),
        ])
        let selected = try UpdateSelector.newestUpdate(
            in: feed,
            channel: .nightly,
            installed: .init(version: "1.8.0", build: 10),
            systemVersion: "14.6"
        )
        #expect(selected?.version == "2.0.0-beta.2")
        #expect(try ReleaseVersion("1.0.0-beta.10") < ReleaseVersion("1.0.0"))
        #expect(throws: UpdateError.self) { _ = try ReleaseVersion("1..0") }
    }

    @Test func fetchRequiresHTTPSValidStatusSchemaAndMatchingChannel() async throws {
        let release = UpdateRelease(
            version: "1.1.0",
            build: 2,
            publishedAt: Date(timeIntervalSince1970: 1_000),
            minimumSystemVersion: "14.0",
            artifact: .init(
                url: URL(string: "https://updates.example/Filicon.zip")!,
                format: .appZip,
                sha256: String(repeating: "a", count: 64),
                size: 42
            )
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(UpdateFeed(channel: .stable, releases: [release]))
        let feedURL = URL(string: "https://updates.example/stable.json")!
        let service = UpdateService(feedLoader: { url in
            (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let loaded = try await service.fetchFeed(from: feedURL, channel: .stable)
        #expect(loaded.releases == [release])
        await #expect(throws: UpdateError.self) {
            _ = try await service.fetchFeed(from: URL(string: "http://updates.example/stable.json")!, channel: .stable)
        }
        await #expect(throws: UpdateError.self) {
            _ = try await service.fetchFeed(from: feedURL, channel: .dogfood)
        }
    }

    @Test func feedRejectsCredentialURLsAndOversizedResponses() async throws {
        let origin = URL(string: "https://updates.example/stable.json")!
        let credentialURL = URL(string: "https://user:fixture@updates.example/stable.json")!
        let downgradedURL = URL(string: "http://updates.example/stable.json")!
        #expect(UpdateURLPolicy.permits(origin))
        #expect(!UpdateURLPolicy.permits(credentialURL))
        #expect(!UpdateURLPolicy.permits(downgradedURL))
        #expect(throws: UpdateError.insecureURL) {
            _ = try UpdateConfiguration(feedURL: credentialURL, requiresSignature: false)
        }
        let service = UpdateService(feedLoader: { url in
            let data = Data(repeating: 0, count: 1024 * 1024 + 1)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        await #expect(throws: UpdateError.insecureURL) { _ = try await service.fetchFeed(from: credentialURL, channel: .stable) }
        await #expect(throws: UpdateError.feedTooLarge) { _ = try await service.fetchFeed(from: origin, channel: .stable) }
    }

    @Test func signedArtifactIsVerifiedAndAtomicallyStaged() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-updater-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "download.zip")
        let payload = Data("verified update payload".utf8)
        try payload.write(to: source)
        let privateKey = Curve25519.Signing.PrivateKey()
        let signature = try privateKey.signature(for: payload).base64EncodedString()
        let artifactURL = URL(string: "https://updates.example/Filicon-1.2.0.zip")!
        let artifact = UpdateArtifact(
            url: artifactURL,
            format: .appZip,
            sha256: try ArtifactVerifier.sha256(file: source),
            size: Int64(payload.count),
            ed25519Signature: signature
        )
        let release = UpdateRelease(
            version: "1.2.0",
            build: 12,
            publishedAt: Date(timeIntervalSince1970: 2_000),
            minimumSystemVersion: "14.0",
            artifact: artifact
        )
        let downloads = UpdateDownloadCounter()
        let service = UpdateService(artifactDownloader: { url in
            await downloads.record()
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let policy = SignaturePolicy.required(publicKey: privateKey.publicKey.rawRepresentation)
        let staged = try await service.downloadAndStage(
            release,
            in: staging,
            signaturePolicy: policy,
            now: Date(timeIntervalSince1970: 3_000)
        )
        let committed = staging.appending(path: "1.2.0-12", directoryHint: .isDirectory)
        #expect(staged.artifactPath == "Filicon-1.2.0.zip")
        let committedArtifact = committed.appending(path: staged.artifactPath)
        let committedMetadata = committed.appending(path: "staged-update.json")
        #expect(try Data(contentsOf: committedArtifact) == payload)
        let originalMetadata = try Data(contentsOf: committedMetadata)
        #expect((try FileManager.default.contentsOfDirectory(atPath: staging.path)).allSatisfy { !$0.hasPrefix(".pending-") })

        var colliding = release
        colliding.artifact.url = URL(string: "https://updates.example/STAGED-UPDATE.json")!
        await #expect(throws: UpdateError.invalidArtifactName) {
            _ = try await service.downloadAndStage(colliding, in: staging, signaturePolicy: policy)
        }
        #expect(await downloads.count == 1)

        let invalidMetadata: [(Int64, String?, UpdateError)] = [
            (0, signature, .invalidArtifactSize),
            (ArtifactVerifier.maximumArchiveBytes + 1, signature, .artifactTooLarge),
            (Int64(payload.count), nil, .missingSignature),
            (Int64(payload.count), "not-a-valid-signature", .invalidSignature)
        ]
        for (size, signature, error) in invalidMetadata {
            var malformed = release
            malformed.artifact.size = size
            malformed.artifact.ed25519Signature = signature
            await #expect(throws: error) {
                _ = try await service.downloadAndStage(malformed, in: staging, signaturePolicy: policy)
            }
        }
        #expect(await downloads.count == 1)

        var tampered = release
        tampered.artifact.sha256 = String(repeating: "f", count: 64)
        await #expect(throws: UpdateError.checksumMismatch) {
            _ = try await service.downloadAndStage(tampered, in: staging, signaturePolicy: policy)
        }
        #expect(try Data(contentsOf: committedMetadata) == originalMetadata)
        #expect(try Data(contentsOf: committedArtifact) == payload)

        let replacementTime = Date(timeIntervalSince1970: 4_000)
        _ = try await service.downloadAndStage(release, in: staging, signaturePolicy: policy, now: replacementTime)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let replacement = try decoder.decode(StagedUpdate.self, from: Data(contentsOf: committedMetadata))
        #expect(replacement.stagedAt == replacementTime)
        #expect(try Data(contentsOf: committedArtifact) == payload)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path) == ["1.2.0-12"])
    }

    @Test func streamingArchiveRequiresFullExactResponseAndRemovesOwnPartialFile() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-stream-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateArchiveProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let destination = root.appending(path: "update.zip")
        let count = Int64(UpdateArchiveProtocol.payload.count)
        let rejected: [(String, Int64, UpdateError)] = [
            ("declared.zip", count, .sizeMismatch(expected: count, actual: 9)),
            ("stream.zip", count - 1, .sizeMismatch(expected: count - 1, actual: count)),
            ("short.zip", count, .sizeMismatch(expected: count, actual: 40_000)),
            ("partial.zip", count, .invalidHTTPStatus(206)),
        ]
        for (name, expectedSize, error) in rejected {
            let origin = try #require(URL(string: "https://updates.example/\(name)"))
            await #expect(throws: error) {
                _ = try await UpdateService.streamArtifact(from: origin, to: destination,
                                                           expectedSize: expectedSize, session: session)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }

        let valid = try #require(URL(string: "https://updates.example/valid.zip"))
        let progress = UpdateProgressRecorder()
        let response = try await UpdateService.streamArtifact(
            from: valid, to: destination, expectedSize: count, session: session,
            progress: { await progress.record($0) }
        )
        #expect(response.statusCode == 200)
        #expect(await progress.percentages == [0, 99, 100])
        #expect(try Data(contentsOf: destination) == UpdateArchiveProtocol.payload)
    }

    @Test func offlineUpdateCheckPreservesActiveDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "fixture.zip")
        let bytes = Data("fixture update archive".utf8)
        try bytes.write(to: source)
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/fixture.zip")!, format: .appZip,
                                      sha256: try ArtifactVerifier.sha256(file: source), size: Int64(bytes.count))
        let release = UpdateRelease(version: "2.0.0", build: 20, publishedAt: .distantPast,
                                   minimumSystemVersion: "14.0", artifact: artifact)
        let staging = root.appending(path: "staging")
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { resume.continuation.finish() }
        let downloadingService = UpdateService(artifactDownloader: { url in
            entered.continuation.yield(())
            for await _ in resume.stream { break }
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let download = Task {
            defer { entered.continuation.finish() }
            return try await downloadingService.downloadAndStage(release, in: staging)
        }
        defer { download.cancel() }
        for await _ in entered.stream { break }
        let activeName = try #require(FileManager.default.contentsOfDirectory(atPath: staging.path).first)
        #expect(activeName.hasPrefix(PendingUpdateDownload.directoryPrefix))
        let active = staging.appending(path: activeName)

        let prefix = PendingUpdateDownload.directoryPrefix
        let interrupted = staging.appending(path: prefix + UUID().uuidString)
        let alias = staging.appending(path: prefix + UUID().uuidString)
        let olderPending = staging.appending(path: ".pending-\(UUID().uuidString)")
        for directory in [interrupted, olderPending] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try bytes.write(to: directory.appending(path: "partial.zip"))
        }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: olderPending)

        let offlineService = UpdateService(feedLoader: { _ in
            #expect(!FileManager.default.fileExists(atPath: interrupted.path))
            throw URLError(.notConnectedToInternet)
        })
        let manager = UpdateManager(service: offlineService, stagingRoot: staging)
        let configuration = try UpdateConfiguration(feedURL: URL(string: "https://updates.example/stable.json")!,
                                                     requiresSignature: false)
        let result = await manager.check(configuration: configuration, installed: .init(version: "1.0.0", build: 1),
                                         systemVersion: "14.0")
        #expect(result == .connectionUnavailable(.checking))
        #expect(FileManager.default.fileExists(atPath: active.path))
        #expect(try Data(contentsOf: alias.appending(path: "partial.zip")) == bytes)

        resume.continuation.yield(())
        let staged = try await download.value
        let installedCache = try UpdateService.stagingDirectory(for: release, in: staging)
        #expect(try Data(contentsOf: installedCache.appending(path: staged.artifactPath)) == bytes)
        #expect(!FileManager.default.fileExists(atPath: active.path))
    }

    @Test func offlineUpdateCheckPrunesOnlyCompleteCachesAtOrBelowInstalledVersion() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "filicon-staged-cache-\(UUID())")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let archive = root.appending(path: "fixture.zip")
        let bytes = Data("fixture update archive".utf8)
        try bytes.write(to: archive)
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/fixture.zip")!, format: .appZip,
                                      sha256: try ArtifactVerifier.sha256(file: archive), size: Int64(bytes.count))
        let staging = root.appending(path: "staging")
        let service = UpdateService(feedLoader: { _ in throw URLError(.notConnectedToInternet) },
                                    artifactDownloader: { url in
            (archive, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        func stage(_ version: String, _ build: Int) async throws -> URL {
            let release = UpdateRelease(version: version, build: build, publishedAt: .distantPast,
                                       minimumSystemVersion: "14.0", artifact: artifact)
            _ = try await service.downloadAndStage(release, in: staging)
            return try UpdateService.stagingDirectory(for: release, in: staging)
        }
        let older = try await stage("1.9.0", 99)
        let priorBuild = try await stage("2.0.0", 19)
        let installed = try await stage("2.0.0", 20)
        let newerBuild = try await stage("2.0.0", 21)
        let newerVersion = try await stage("2.1.0", 1)
        let withExtraFile = try await stage("1.0.0", 1)
        try bytes.write(to: withExtraFile.appending(path: ".notes"))
        let wrongDirectory = staging.appending(path: "1.1.1-9")
        try files.moveItem(at: try await stage("1.0.0", 2), to: wrongDirectory)
        let linkedArtifact = try await stage("1.0.0", 3)
        try files.removeItem(at: linkedArtifact.appending(path: "fixture.zip"))
        try files.createSymbolicLink(at: linkedArtifact.appending(path: "fixture.zip"), withDestinationURL: archive)
        let linkedDirectory = try await stage("1.0.0", 4)
        let outside = root.appending(path: "outside")
        try files.moveItem(at: linkedDirectory, to: outside)
        try files.createSymbolicLink(at: linkedDirectory, withDestinationURL: outside)
        let truncated = try await stage("1.0.0", 5)
        try Data().write(to: truncated.appending(path: "fixture.zip"))

        let manager = UpdateManager(service: service, stagingRoot: staging)
        let configuration = try UpdateConfiguration(feedURL: URL(string: "https://updates.example/stable.json")!,
                                                     requiresSignature: false)
        let result = await manager.check(configuration: configuration, installed: .init(version: "2.0.0", build: 20),
                                         systemVersion: "14.0")
        #expect(result == .connectionUnavailable(.checking))
        #expect(try Set(files.contentsOfDirectory(atPath: staging.path)) == Set(
            [newerBuild, newerVersion, withExtraFile, wrongDirectory, linkedArtifact, linkedDirectory, truncated]
                .map(\.lastPathComponent)
        ))
        for removed in [older, priorBuild, installed] {
            #expect(!files.fileExists(atPath: removed.path))
        }
        #expect(try Data(contentsOf: archive) == bytes)
        #expect(try Data(contentsOf: outside.appending(path: "fixture.zip")) == bytes)
    }

    @Test(arguments: [false, true], [nil, 429, 503] as [Int?])
    func interruptedNetworkDownloadKeepsRetryForSameTrust(automatic: Bool, status: Int?) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "fixture.zip")
        let bytes = Data("signed retry fixture".utf8)
        try bytes.write(to: source)
        let key = Curve25519.Signing.PrivateKey()
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/Filicon.zip")!, format: .appZip,
                                      sha256: try ArtifactVerifier.sha256(file: source), size: Int64(bytes.count),
                                      ed25519Signature: try key.signature(for: bytes).base64EncodedString())
        let release = UpdateRelease(version: "2.0.0", build: 20, publishedAt: .distantPast,
                                   minimumSystemVersion: "14.0", artifact: artifact)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let feed = try encoder.encode(UpdateFeed(channel: .stable, releases: [release]))
        let checks = UpdateDownloadCounter(), downloads = UpdateDownloadCounter()
        let service = UpdateService(feedLoader: { url in
            await checks.record()
            if await checks.count > 1 {
                guard let status else { throw URLError(.timedOut) }
                return (Data(), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            return (feed, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, artifactDownloader: { url in
            await downloads.record()
            if await downloads.count == 1 {
                guard let status else { throw URLError(.networkConnectionLost) }
                return (source, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let configuration = try UpdateConfiguration(
            feedURL: URL(string: "https://updates.example/stable.json")!, automaticallyChecks: false,
            automaticallyDownloads: automatic, trustedEd25519PublicKey: key.publicKey.rawRepresentation)
        let installed = InstalledVersion(version: "1.0.0", build: 1)
        let staging = root.appending(path: "staging")
        let manager = UpdateManager(service: service, stagingRoot: staging)
        await manager.startPeriodicChecks(configuration: configuration, installed: installed, systemVersion: "14.0")
        let initial = await manager.check(configuration: configuration, installed: installed, systemVersion: "14.0")
        let interrupted = UpdateState.connectionUnavailable(.downloading(release))
        if automatic {
            #expect(initial == interrupted)
        } else {
            #expect(initial == .available(release))
            #expect(await manager.stage(release, configuration: configuration) == interrupted)
        }
        #expect(await manager.check(configuration: configuration, installed: installed, systemVersion: "14.0") == interrupted)
        let progress = UpdateProgressRecorder()
        let retried = try #require(stagedResult(await manager.stage(release, configuration: configuration, observer: { state in
            if let percent = state.downloadProgressPercent { await progress.record(percent) }
        })))
        #expect(await progress.percentages == [100])
        #expect(retried.0.release == release)
        #expect(try Data(contentsOf: retried.1.appending(path: retried.0.artifactPath)) == bytes)
        #expect(await checks.count == 2)
        #expect(await downloads.count == 2)
        #expect(await manager.check(configuration: configuration, installed: installed, systemVersion: "14.0")
            == .staged(retried.0, directory: retried.1))

        var changedTrust = configuration
        changedTrust.feedURL = URL(string: "https://other-updates.example/stable.json")!
        await manager.startPeriodicChecks(configuration: changedTrust, installed: installed, systemVersion: "14.0")
        #expect(await manager.stage(release, configuration: changedTrust) == .idle)
        #expect(await downloads.count == 2)
    }

    @Test func certificateFailureDoesNotLookLikeATemporaryConnectionLoss() async throws {
        let service = UpdateService(feedLoader: { _ in throw URLError(.serverCertificateUntrusted) })
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-tls-\(UUID().uuidString)")
        let manager = UpdateManager(service: service, stagingRoot: root)
        let configuration = try UpdateConfiguration(feedURL: URL(string: "https://updates.example/stable.json")!,
                                                    requiresSignature: false)
        let failure = await manager.check(configuration: configuration, installed: .init(version: "1.0.0", build: 1),
                                          systemVersion: "14.0")
        guard case .failed = failure else { Issue.record("Expected a TLS verification failure"); return }
        #expect(failure.downloadableRelease == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func preparedZipPlanIsBesideTheApplicationForTheHelper(nested: Bool, replacingExisting: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-zip-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let payload = root.appending(path: "Payload", directoryHint: .isDirectory)
        let app = payload.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
        let macOS = contents.appending(path: "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macOS.appending(path: "Filicon"))
        let info: [String: Any] = ["CFBundleIdentifier": "com.filicon.test-update", "CFBundleExecutable": "Filicon",
                                   "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "12"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        func run(_ executable: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", app.path])
        let archive = staging.appending(path: "update.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", (nested ? payload : app).path, archive.path])
        let originalArchive = try Data(contentsOf: archive)
        let key = Curve25519.Signing.PrivateKey()
        let policy = SignaturePolicy.required(publicKey: key.publicKey.rawRepresentation)
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/update.zip")!, format: .appZip,
                                      sha256: try ArtifactVerifier.sha256(file: archive), size: Int64(originalArchive.count),
                                      ed25519Signature: try key.signature(for: originalArchive).base64EncodedString())
        let release = UpdateRelease(version: "1.2.0", build: 12, publishedAt: Date(), minimumSystemVersion: "14.0", artifact: artifact)
        let staged = StagedUpdate(release: release, artifactPath: "update.zip", stagedAt: Date())
        let coordinator = UpdateInstallCoordinator()
        if !nested && !replacingExisting {
            var changedArchive = originalArchive
            changedArchive[changedArchive.startIndex] ^= 1
            try changedArchive.write(to: archive)
            await #expect(throws: UpdateError.checksumMismatch) {
                _ = try await coordinator.prepare(staged: staged, stagingDirectory: staging,
                    targetApplication: root.appending(path: "target/Filicon.app"),
                    expectedBundleIdentifier: "com.filicon.test-update", sourceProcessIdentifier: 0)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path) == ["update.zip"])
            try originalArchive.write(to: archive)
            let unrelatedKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
            await #expect(throws: UpdateError.invalidSignature) {
                _ = try await coordinator.prepare(staged: staged, stagingDirectory: staging,
                    targetApplication: root.appending(path: "target/Filicon.app"),
                    expectedBundleIdentifier: "com.filicon.test-update", signaturePolicy: .required(publicKey: unrelatedKey),
                    sourceProcessIdentifier: 0)
            }
        }
        let plan = try await coordinator.prepare(staged: staged, stagingDirectory: staging,
            targetApplication: root.appending(path: "target/Filicon.app"), expectedBundleIdentifier: "com.filicon.test-update",
            signaturePolicy: policy, sourceProcessIdentifier: 0)
        // Staging the same version replaces this directory. The prepared
        // app and its helper plan must survive retirement of the old copy.
        try FileManager.default.removeItem(at: staging)
        let helperPlanURL = plan.preparedApplication.deletingLastPathComponent().appending(path: "install-plan.json")
        let decoded = try JSONDecoder().decode(PreparedUpdateInstall.self, from: Data(contentsOf: helperPlanURL))
        #expect(decoded == plan)
        let helper = root.appending(path: "capture-helper.sh")
        try "#!/bin/sh\ndir=$(dirname \"$0\")\n/bin/cat \"$1\" > \"$dir/helper-plan.tmp\" && /bin/mv \"$dir/helper-plan.tmp\" \"$dir/helper-plan-copy.json\"\n".write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        try coordinator.launchHelper(for: plan, helperURL: helper)
        let captured = root.appending(path: "helper-plan-copy.json")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: captured.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let helperPlan = try JSONDecoder().decode(PreparedUpdateInstall.self, from: Data(contentsOf: captured))
        #expect(helperPlan == plan)
        try FileManager.default.createDirectory(at: plan.targetApplication.deletingLastPathComponent(), withIntermediateDirectories: true)
        var isolatedPlan = helperPlan
        isolatedPlan.relaunchAfterInstall = false
        if replacingExisting {
            try FileManager.default.copyItem(at: app, to: plan.targetApplication)
            func setInstalledVersion(_ version: String, build: Int) throws {
                var previous = info
                previous["CFBundleShortVersionString"] = version
                previous["CFBundleVersion"] = String(build)
                try PropertyListSerialization.data(fromPropertyList: previous, format: .xml, options: 0)
                    .write(to: plan.targetApplication.appending(path: "Contents/Info.plist"))
                try run("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", plan.targetApplication.path])
            }
            for (version, build) in [("1.2.0", 12), ("1.2", 13), ("1.3.0", 10)] {
                try setInstalledVersion(version, build: build)
                try PreparedUpdateApplier.apply(isolatedPlan)
                try ApplicationBundleVerifier.verify(plan.targetApplication, bundleIdentifier: "com.filicon.test-update",
                    version: version, build: build)
                #expect(FileManager.default.fileExists(atPath: plan.preparedApplication.path))
            }
            try setInstalledVersion("1.2", build: 11)
        }
        try PreparedUpdateApplier.apply(isolatedPlan)
        try ApplicationBundleVerifier.verify(isolatedPlan.targetApplication, bundleIdentifier: "com.filicon.test-update", version: "1.2.0", build: 12)
        #expect(!FileManager.default.fileExists(atPath: isolatedPlan.preparedApplication.path))
        try PreparedUpdateApplier.apply(isolatedPlan)
        try ApplicationBundleVerifier.verify(isolatedPlan.targetApplication, bundleIdentifier: "com.filicon.test-update", version: "1.2.0", build: 12)
    }

    @Test func installPlanRejectsNonAppTargets() throws {
        _ = try UpdateInstallPlan(
            stagedArtifact: URL(fileURLWithPath: "/tmp/Filicon.zip"),
            expectedBundleIdentifier: "com.filicon.app",
            targetApplication: URL(fileURLWithPath: "/Applications/Filicon.app")
        )
        #expect(throws: UpdateError.self) {
            _ = try UpdateInstallPlan(
                stagedArtifact: URL(fileURLWithPath: "/tmp/Filicon.zip"),
                expectedBundleIdentifier: "com.filicon.app",
                targetApplication: URL(fileURLWithPath: "/tmp/not-an-app")
            )
        }
    }

    @Test func installLocationChecksTheDestinationWithoutTouchingTheApp() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "filicon-update-location-\(UUID().uuidString)")
        let parent = root.appending(path: "Applications")
        let app = parent.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let alias = parent.appending(path: "Alias.app")
        try files.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let marker = app.appending(path: "existing")
        let existing = Data("original app".utf8)
        try existing.write(to: marker)
        let coordinator = UpdateInstallCoordinator()

        try await coordinator.checkInstallLocation(app)
        #expect(try files.contentsOfDirectory(atPath: parent.path) == ["Filicon.app"])
        #expect(try Data(contentsOf: marker) == existing)

        try files.createSymbolicLink(at: alias, withDestinationURL: app)
        await #expect(throws: UpdateInstallBlock.locationUnavailable) {
            try await coordinator.checkInstallLocation(alias)
        }
        if geteuid() != 0 {
            try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
            defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
            await #expect(throws: UpdateInstallBlock.permissionDenied) {
                try await coordinator.checkInstallLocation(app)
            }
        }
    }

    @Test func installLocationRejectsAnAppRunningFromAReadOnlyDiskImage() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "filicon-update-disk-\(UUID().uuidString)")
        let source = root.appending(path: "source")
        let image = root.appending(path: "source.dmg")
        let mount = root.appending(path: "mounted")
        try files.createDirectory(at: source.appending(path: "Filicon.app"), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: mount, withIntermediateDirectories: false)

        func diskImage(_ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try diskImage(["create", "-quiet", "-fs", "HFS+", "-format", "UDRO", "-srcfolder", source.path, image.path])
        try diskImage(["attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer { try? diskImage(["detach", "-quiet", mount.path]) }
        await #expect(throws: UpdateInstallBlock.readOnlyVolume) {
            try await UpdateInstallCoordinator().checkInstallLocation(mount.appending(path: "Filicon.app"))
        }
    }

    @Test func requiringASigningTeamRejectsAnOtherwiseValidAdHocBundle() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-team-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Filicon.app")
        let contents = app.appending(path: "Contents")
        let binaries = contents.appending(path: "MacOS")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binaries.appending(path: "Filicon"))
        let identifier = "com.filicon.test-update"
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Filicon", "CFBundlePackageType": "APPL",
                    "CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "12"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        try sign.run()
        sign.waitUntilExit()
        try #require(sign.terminationStatus == 0)

        try ApplicationBundleVerifier.verify(app, bundleIdentifier: identifier, version: "1.2.0", build: 12,
                                             requiringSigningTeam: nil)
        #expect(throws: UpdateError.codeSignatureInvalid(errSecCSReqFailed)) {
            try ApplicationBundleVerifier.verify(app, bundleIdentifier: identifier, version: "1.2.0", build: 12,
                                                 requiringSigningTeam: "ZZZZZZZZZZ")
        }
    }

    @Test func signedBundleMinimumIsVerifiedBeforeInstallation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-os-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: "Filicon.app")
        let contents = app.appending(path: "Contents")
        let binaries = contents.appending(path: "MacOS")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binaries.appending(path: "Filicon"))
        let identifier = "com.filicon.test-update"
        let minimum = "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion + 1).0"
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Filicon", "CFBundlePackageType": "APPL",
                    "CFBundleShortVersionString": "1.2.0", "CFBundleVersion": "12", "LSMinimumSystemVersion": minimum]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(path: "Info.plist"))
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        try sign.run()
        sign.waitUntilExit()
        try #require(sign.terminationStatus == 0)

        #expect(throws: UpdateError.incompatibleSystem(minimumVersion: minimum)) {
            try ApplicationBundleVerifier.verify(app, bundleIdentifier: identifier, version: "1.2.0", build: 12,
                                                 requiringSigningTeam: nil)
        }
    }

    @Test func preparedInstallReplacesAtomicallyAndRollsBackOnPostMoveFailure() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared,
            targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app",
            expectedVersion: "1.2.0",
            expectedBuild: 12,
            sourceProcessIdentifier: 0,
            relaunchAfterInstall: false
        )
        try PreparedUpdateApplier.apply(plan, verifier: { url, _, _, _ in
            guard FileManager.default.fileExists(atPath: url.appending(path: "marker").path) else {
                throw UpdateError.invalidApplicationBundle("missing fixture marker")
            }
        })
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
        #expect(!FileManager.default.fileExists(atPath: prepared.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.contains("backup-") })

        let preparedFailure = root.appending(path: "retry/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: preparedFailure, withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: preparedFailure.appending(path: "marker"))
        let failingPlan = try PreparedUpdateInstall(
            preparedApplication: preparedFailure,
            targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app",
            expectedVersion: "1.3.0",
            expectedBuild: 13,
            sourceProcessIdentifier: 0,
            relaunchAfterInstall: false
        )
        #expect(throws: UpdateError.self) {
            try PreparedUpdateApplier.apply(failingPlan, verifier: { url, _, version, _ in
                let marker = try String(contentsOf: url.appending(path: "marker"), encoding: .utf8)
                if url.standardizedFileURL == target.standardizedFileURL, version != nil, marker == "bad" {
                    throw UpdateError.codeSignatureInvalid(-1)
                }
            })
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: preparedFailure.appending(path: "marker"), encoding: .utf8) == "bad")
    }

    @Test func competingHelperLeavesTheInstalledAndPreparedAppsIntact() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        let parentDescriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(parentDescriptor >= 0)
        defer { close(parentDescriptor) }
        try #require(flock(parentDescriptor, LOCK_EX | LOCK_NB) == 0)
        let plan = try PreparedUpdateInstall(preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0", expectedBuild: 12,
            sourceProcessIdentifier: 0, relaunchAfterInstall: false)
        #expect(throws: UpdateError.self) {
            try PreparedUpdateApplier.apply(plan, verifier: { _, _, _, _ in })
        }
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(FileManager.default.fileExists(atPath: prepared.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.contains("backup-") })
    }

    @Test func runningSourceProcessPreventsInstallationAfterWaitTimeout() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-running-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0",
            expectedBuild: 12, sourceProcessIdentifier: ProcessInfo.processInfo.processIdentifier,
            relaunchAfterInstall: false
        )
        #expect(throws: UpdateError.self) {
            try PreparedUpdateApplier.apply(plan, fileManager: .default, verifier: { _, _, _, _ in }, processExitTimeout: 0.01)
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "old")
        #expect(try String(contentsOf: prepared.appending(path: "marker"), encoding: .utf8) == "new")
    }

    @Test func rejectedReopenReportsFailureAfterCommittingTheVerifiedUpdate() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-relaunch-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "RelaunchFixture.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/RelaunchFixture.app", directoryHint: .isDirectory)
        let contents = prepared.appending(path: "Contents", directoryHint: .isDirectory)
        let executable = contents.appending(path: "MacOS/Unlaunchable")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let identifier = "org.example.filicon.relaunch-test.\(UUID().uuidString)"
        let info = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Unlaunchable"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(path: "Info.plist"))
        try Data("non-executable fixture".utf8).write(to: executable)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: identifier, expectedVersion: "1.2.0", expectedBuild: 12, sourceProcessIdentifier: 0)

        do {
            try PreparedUpdateApplier.apply(plan, verifier: { _, _, _, _ in })
            Issue.record("Expected macOS to reject reopening the fixture")
        } catch let UpdateError.relaunchFailed(details) {
            #expect(!details.isEmpty)
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.contains("backup-") })
    }

    @Test func installationContinuesAfterSourceProcessExits() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-exited-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["0.1"]
        try process.run()
        defer { if process.isRunning { process.terminate() }; process.waitUntilExit() }
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0",
            expectedBuild: 12, sourceProcessIdentifier: process.processIdentifier,
            relaunchAfterInstall: false
        )
        try PreparedUpdateApplier.apply(plan, fileManager: .default, verifier: { _, _, _, _ in }, processExitTimeout: 5)
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
    }

    @Test func partialBackupCleanupFailurePreservesVerifiedNewApplication() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-cleanup-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0",
            expectedBuild: 12, sourceProcessIdentifier: 0, relaunchAfterInstall: false
        )
        do {
            try PreparedUpdateApplier.apply(plan, fileManager: PartiallyFailingBackupCleanup(), verifier: { _, _, _, _ in })
        } catch {
            // An error may be reported, but it must never discard the only
            // verified, complete application after cleanup began.
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
    }

    @Test func failedRestoreReportsThePreservedBackupLocation() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-restore-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0",
            expectedBuild: 12, sourceProcessIdentifier: 0, relaunchAfterInstall: false
        )
        var failureMessage = ""
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        do {
            try PreparedUpdateApplier.apply(plan, verifier: { url, _, version, _ in
                if url.standardizedFileURL == target.standardizedFileURL, version != nil {
                    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
                    throw UpdateError.codeSignatureInvalid(-1)
                }
            })
            Issue.record("Installation should fail")
        } catch let UpdateError.installFailed(message) {
            failureMessage = message
        }
        let backups = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".backup-") }
        #expect(backups.count == 1)
        if let backup = backups.first {
            let app = backup.appending(path: "Filicon.app")
            #expect(try String(contentsOf: app.appending(path: "marker"), encoding: .utf8) == "old")
            let reportedPath = try #require(failureMessage.components(separatedBy: "backup location: ").dropFirst().first)
            let reported = URL(fileURLWithPath: reportedPath).resolvingSymlinksInPath()
            #expect(reported.path == app.resolvingSymlinksInPath().path)
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "new")
        #expect(try String(contentsOf: prepared.appending(path: "marker"), encoding: .utf8) == "new")
    }

    @Test func failedExistingApplicationVerificationPreservesBothApplications() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-install-reject-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appending(path: "Filicon.app", directoryHint: .isDirectory)
        let prepared = root.appending(path: "prepared/Filicon.app", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: prepared, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: target.appending(path: "marker"))
        try Data("new".utf8).write(to: prepared.appending(path: "marker"))
        let plan = try PreparedUpdateInstall(
            preparedApplication: prepared, targetApplication: target,
            expectedBundleIdentifier: "com.filicon.app", expectedVersion: "1.2.0",
            expectedBuild: 12, sourceProcessIdentifier: 0, relaunchAfterInstall: false
        )
        #expect(throws: UpdateError.self) {
            try PreparedUpdateApplier.apply(plan, verifier: { url, _, version, _ in
                if url.standardizedFileURL == target.standardizedFileURL && version == nil {
                    throw UpdateError.codeSignatureInvalid(-1)
                }
            })
        }
        #expect(try String(contentsOf: target.appending(path: "marker"), encoding: .utf8) == "old")
        #expect(try String(contentsOf: prepared.appending(path: "marker"), encoding: .utf8) == "new")
    }

    @Test func managerChecksChannelAndPublishesAvailableState() async throws {
        let artifact = UpdateArtifact(
            url: URL(string: "https://updates.example/Filicon.zip")!,
            format: .appZip,
            sha256: String(repeating: "a", count: 64),
            size: 10
        )
        let release = UpdateRelease(
            version: "1.1.0",
            build: 2,
            publishedAt: Date(timeIntervalSince1970: 1_000),
            minimumSystemVersion: "14.0",
            artifact: artifact
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let payload = try encoder.encode(UpdateFeed(channel: .dogfood, releases: [release]))
        let service = UpdateService(feedLoader: { url in
            (payload, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let manager = UpdateManager(service: service, stagingRoot: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let configuration = try UpdateConfiguration(
            channel: .dogfood,
            feedURL: URL(string: "https://updates.example/dogfood.json")!,
            automaticallyChecks: true,
            automaticallyDownloads: false,
            requiresSignature: false
        )
        let state = await manager.check(
            configuration: configuration,
            installed: .init(version: "1.0.0", build: 1),
            systemVersion: "14.6"
        )
        #expect(state == .available(release))
        #expect(await manager.snapshot() == .available(release))
    }

    @Test func managerReusesOnlyAnIntactArtifactAdmittedByItsCurrentFeed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-reuse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "download.zip")
        let bytes = Data("cached ZIP".utf8)
        try bytes.write(to: source)
        let key = Curve25519.Signing.PrivateKey()
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/Filicon.zip")!, format: .appZip,
            sha256: try ArtifactVerifier.sha256(file: source), size: Int64(bytes.count),
            ed25519Signature: try key.signature(for: bytes).base64EncodedString())
        let release = UpdateRelease(version: "2.0.0", build: 20, publishedAt: Date(timeIntervalSince1970: 1_000),
                                   minimumSystemVersion: "14.0", artifact: artifact)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let payload = try encoder.encode(UpdateFeed(channel: .stable, releases: [release]))
        let downloads = UpdateDownloadCounter()
        let service = UpdateService(feedLoader: { url in
            (payload, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, artifactDownloader: { url in
            await downloads.record()
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let configuration = try UpdateConfiguration(
            feedURL: URL(string: "https://updates.example/stable.json")!,
            trustedEd25519PublicKey: key.publicKey.rawRepresentation)
        let installed = InstalledVersion(version: "1.0.0", build: 1)
        let staging = root.appending(path: "staging")
        let first = UpdateManager(service: service, stagingRoot: staging)
        let created = try #require(stagedResult(await first.stage(release, configuration: configuration)))
        #expect(await downloads.count == 1)

        let relaunched = UpdateManager(service: service, stagingRoot: staging)
        let reused = try #require(stagedResult(await relaunched.check(configuration: configuration, installed: installed,
                                                                    systemVersion: "14.0")))
        #expect(reused.0.release == release)
        #expect(reused.1 == created.1)
        #expect(await downloads.count == 1)

        var wrongTrust = configuration
        wrongTrust.trustedEd25519PublicKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let rejected = await relaunched.check(configuration: wrongTrust, installed: installed, systemVersion: "14.0")
        #expect(rejected == .available(release))
        try Data(repeating: 0, count: bytes.count).write(to: reused.1.appending(path: reused.0.artifactPath), options: .atomic)
        let corrupted = await relaunched.check(configuration: configuration, installed: installed, systemVersion: "14.0")
        #expect(corrupted == .available(release))
        #expect(await downloads.count == 1)
    }

    @Test func updateChecksOfferCompatibleReleasesOrExplainTheMinimumSystem() async throws {
        let older = UpdateRelease(version: "2.0.0", build: 20, publishedAt: .distantPast, minimumSystemVersion: "14.0",
            artifact: .init(url: URL(string: "https://updates.example/Filicon.zip")!, format: .appZip,
                            sha256: String(repeating: "a", count: 64), size: 5))
        var newer = older
        newer.version = "3.0.0"
        newer.minimumSystemVersion = "15.0"
        var newest = newer
        newest.version = "3.1.0"
        newest.minimumSystemVersion = "26.0"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let bytes = try encoder.encode(UpdateFeed(channel: .stable, releases: [newest, older, newer]))
        let service = UpdateService(feedLoader: { url in
            (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, artifactDownloader: { _ in
            Issue.record("A release below the required version must never start a download")
            throw CancellationError()
        })
        let staging = FileManager.default.temporaryDirectory.appending(path: "filicon-required-release-\(UUID().uuidString)")
        let manager = UpdateManager(service: service, stagingRoot: staging)
        let configuration = try UpdateConfiguration(feedURL: URL(string: "https://updates.example/stable.json")!,
            requiresSignature: false, minimumRequiredVersion: "3.0.0")
        let installed = InstalledVersion(version: "1.0.0", build: 1)
        let checkedAt = Date(timeIntervalSince1970: 2_000)
        var optionalUpdates = configuration
        optionalUpdates.minimumRequiredVersion = nil
        #expect(await manager.check(configuration: optionalUpdates, installed: installed, systemVersion: "14.8.7") == .available(older))
        #expect(await manager.check(configuration: optionalUpdates,
            installed: InstalledVersion(version: older.version, build: older.build), systemVersion: "14.8.7", now: checkedAt)
            == .incompatibleSystem(checkedAt: checkedAt, minimumVersion: "15.0"))
        let unavailable = await manager.check(configuration: configuration, installed: installed, systemVersion: "14.8.7",
                                              now: checkedAt)
        #expect(unavailable == .incompatibleSystem(checkedAt: checkedAt, minimumVersion: "15.0"))
        #expect(await manager.stage(older, configuration: configuration) == unavailable)
        #expect(await manager.check(configuration: configuration, installed: installed, systemVersion: "15.0")
            == .available(newer))
        var unmetRequirement = configuration
        unmetRequirement.minimumRequiredVersion = "4.0.0"
        #expect(await manager.check(configuration: unmetRequirement, installed: installed, systemVersion: "14.8.7", now: checkedAt)
            == .requiredUpdateUnavailable(checkedAt: checkedAt))
    }

    @Test(arguments: [false, true], [false, true])
    func changingReleasePolicyDiscardsAnInFlightCheckOrDownload(whileDownloading: Bool, raisesMinimum: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "filicon-update-switch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appending(path: "old.zip")
        let bytes = Data("old channel ZIP".utf8)
        try bytes.write(to: source)
        let key = Curve25519.Signing.PrivateKey()
        let artifact = UpdateArtifact(url: URL(string: "https://updates.example/Filicon.zip")!, format: .appZip,
            sha256: try ArtifactVerifier.sha256(file: source), size: Int64(bytes.count),
            ed25519Signature: try key.signature(for: bytes).base64EncodedString())
        let release = UpdateRelease(version: "2.0.0", build: 20, publishedAt: Date(timeIntervalSince1970: 1_000),
                                   minimumSystemVersion: "14.0", artifact: artifact)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let oldPayload = try encoder.encode(UpdateFeed(channel: .stable, releases: [release]))
        let newPayload = try encoder.encode(UpdateFeed(channel: .nightly, releases: []))
        let requests = UpdateDownloadCounter()
        let entered = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let service = UpdateService(feedLoader: { url in
            let isOld = url.lastPathComponent == "stable.json"
            await requests.record()
            let isFirstRequest = await requests.count == 1
            if isOld && !whileDownloading && isFirstRequest {
                entered.continuation.yield(())
                for await _ in resume.stream { break }
            }
            return (isOld ? oldPayload : newPayload, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, artifactDownloader: { url in
            entered.continuation.yield(())
            for await _ in resume.stream { break }
            return (source, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let old = try UpdateConfiguration(feedURL: URL(string: "https://updates.example/stable.json")!,
            automaticallyChecks: false, automaticallyDownloads: whileDownloading, trustedEd25519PublicKey: key.publicKey.rawRepresentation)
        var new = try UpdateConfiguration(channel: .nightly, feedURL: URL(string: "https://updates.example/nightly.json")!,
            automaticallyChecks: false, trustedEd25519PublicKey: key.publicKey.rawRepresentation)
        if raisesMinimum {
            new = old
            new.minimumRequiredVersion = "3.0.0"
        }
        let installed = InstalledVersion(version: "1.0.0", build: 1)
        let staging = root.appending(path: "staging")
        let manager = UpdateManager(service: service, stagingRoot: staging)
        await manager.startPeriodicChecks(configuration: old, installed: installed, systemVersion: "14.0")
        let oldCheck = Task { await manager.check(configuration: old, installed: installed, systemVersion: "14.0") }
        defer { resume.continuation.finish() }
        for await _ in entered.stream { break }

        await manager.startPeriodicChecks(configuration: new, installed: installed, systemVersion: "14.0")
        let checkedAt = Date(timeIntervalSince1970: 2_000)
        let current = await manager.check(configuration: new, installed: installed, systemVersion: "14.0", now: checkedAt)
        let expected: UpdateState = raisesMinimum ? .requiredUpdateUnavailable(checkedAt: checkedAt) : .upToDate(checkedAt: checkedAt)
        #expect(current == expected)
        resume.continuation.yield(())
        _ = await oldCheck.value
        #expect(await manager.snapshot() == current)
        #expect(!FileManager.default.fileExists(atPath: staging.appending(path: "2.0.0-20").path))
    }

    private func stagedResult(_ state: UpdateState) -> (StagedUpdate, URL)? {
        guard case .staged(let staged, let directory) = state else { return nil }
        return (staged, directory)
    }
}
