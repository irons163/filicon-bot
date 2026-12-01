import Foundation
import Testing
import FiliconUpdater
import FiliconComputer
@testable import Filicon

@Suite("Updater app presentation", EnglishUITrait())
struct UpdaterPresentationAppIntegrationTests {
    @Test func packagedSourceEnablesManualChecksWithoutCustomSettings() throws {
        let configuration = try #require(try UpdateConfigurationResolver.resolve(environment: [:], infoDictionary: [
            UpdateConfigurationResolver.feedURLInfoKey: "https://updates.example/stable.json",
            UpdateConfigurationResolver.publicKeyInfoKey: Data(repeating: 1, count: 32).base64EncodedString(),
        ]))
        let retry = UpdateSettingsPresentation(configuration: configuration, state: .failed("offline"))
        #expect(retry.sourceHost == "updates.example")
        #expect(retry.canCheck)
        #expect(!UpdateSettingsPresentation(configuration: configuration, state: .checking).canCheck)
        #expect(!UpdateSettingsPresentation(configuration: nil, state: .idle).canCheck)
    }

    @Test func pillExposesDownloadInstallProgressAndRetryActions() throws {
        let release = fixtureRelease()
        let staged = StagedUpdate(release: release, artifactPath: "Filicon.zip", stagedAt: .now)

        #expect(UpdatePillPresentation.make(state: .available(release))?.action == .download)
        #expect(UpdatePillPresentation.make(state: .downloading(release))?.action == nil)
        let verifying = UpdateState.downloading(release, percent: 100)
        #expect(UpdatePillPresentation.make(state: verifying)?.label == "Verifying update…")
        #expect(RequiredUpdatePresentation.make(state: verifying).status == "Verifying update…")
        #expect(verifying.downloadableRelease == nil)
        #expect(UpdatePillPresentation.make(state: .staged(staged, directory: URL(fileURLWithPath: "/tmp/staged")))?.action == .install)
        let failed = try #require(UpdatePillPresentation.make(state: .failed("offline")))
        #expect(failed.action == .check)
        #expect(failed.isError)
        let disconnected = try #require(UpdatePillPresentation.make(state: .connectionUnavailable(.checking)))
        #expect(disconnected.symbolName == "wifi.slash")
        #expect(disconnected.label.contains("Cannot reach the update server"))
        #expect(disconnected.action == .check)
        let interrupted = UpdateState.connectionUnavailable(.downloading(release))
        let downloadRetry = try #require(UpdatePillPresentation.make(state: interrupted))
        #expect(downloadRetry.label.contains("Update download interrupted"))
        #expect(downloadRetry.label.contains("Retry download"))
        #expect(downloadRetry.action == .download)
        #expect(interrupted.downloadableRelease == release)
    }

    @Test func requiredOverlayAlwaysOffersTheActionThatCanAdvanceCurrentState() {
        let release = fixtureRelease()
        let staged = StagedUpdate(release: release, artifactPath: "Filicon.zip", stagedAt: .now)
        #expect(RequiredUpdatePresentation.make(state: .idle).action == .check)
        #expect(RequiredUpdatePresentation.make(state: .available(release)).action == .download)
        #expect(RequiredUpdatePresentation.make(state: .staged(staged, directory: URL(fileURLWithPath: "/tmp/staged"))).action == .install)
        #expect(RequiredUpdatePresentation.make(state: .failed("offline")).actionLabel == "Retry")
        let unavailable = RequiredUpdatePresentation.make(state: .requiredUpdateUnavailable(checkedAt: .now))
        #expect(unavailable.status == "A compatible version that meets the requirement is unavailable.")
        #expect(unavailable.actionLabel == "Check Now")
        #expect(unavailable.action == .check)
        #expect(unavailable.isError)
        let incompatibleState = UpdateState.incompatibleSystem(checkedAt: .now, minimumVersion: "15.0")
        let incompatible = RequiredUpdatePresentation.make(state: incompatibleState)
        #expect(incompatible.status == "Updating Filicon requires macOS 15.0 or later.")
        #expect(incompatible.action == .check)
        #expect(incompatibleState.downloadableRelease == nil)
        let interrupted = RequiredUpdatePresentation.make(state: .connectionUnavailable(.downloading(release)))
        #expect(interrupted.status == "Update download interrupted")
        #expect(interrupted.actionLabel == "Retry download")
        #expect(interrupted.action == .download)

        let directory = URL(fileURLWithPath: "/tmp/staged")
        let blocked = UpdateState.installBlocked(staged, directory: directory, reason: .readOnlyVolume)
        #expect(blocked.stagedInstallation?.update == staged)
        #expect(blocked.stagedInstallation?.directory == directory)
        #expect(blocked.downloadableRelease == nil)
        #expect(UpdatePillPresentation.make(state: blocked)?.action == .install)
        let location = RequiredUpdatePresentation.make(state: blocked)
        #expect(location.status.contains("Copy it to Applications"))
        #expect(location.actionLabel == "Retry Installation")
        #expect(location.action == .install)
    }

    @Test @MainActor func appModelPublishesMinimumVersionRequirement() async {
        let root = TestScratch.directory.appending(path: "filicon-update-policy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = modelWithLegacyMinimum("999.0.0", root: root)
        #expect(model.isUpdateRequired)

        await model.ingestBackendUpdateRequirement(minimumVersion: "998.0.0")
        #expect(model.minimumRequiredVersion == "999.0.0")

        let staged = StagedUpdate(release: fixtureRelease(), artifactPath: "Filicon.zip", stagedAt: .now)
        model.updateState = .staged(staged, directory: root)
        await model.installStagedUpdate()
        #expect(model.updateState == .staged(staged, directory: root))
        #expect(model.errorMessage == nil)
    }

    @Test @MainActor func explicitInstallNeverStartsWhileAppHasActiveWork() async {
        let root = TestScratch.directory.appending(path: "filicon-update-busy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
        let release = fixtureRelease()
        let staged = StagedUpdate(release: release, artifactPath: "Filicon.zip", stagedAt: .now)
        model.updateState = .staged(staged, directory: root)
        model.running.insert(UUID())

        await model.installStagedUpdate()

        #expect(model.updateState == .staged(staged, directory: root))
        #expect(model.errorMessage?.contains("busy") == true)
    }

    @Test @MainActor func remoteLifecycleRequirementImmediatelyRaisesRuntimeGate() async {
        let root = TestScratch.directory.appending(path: "filicon-update-runtime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = modelWithLegacyMinimum(nil, root: root)

        await model.applyRemoteComputerStatus(.init(state: .running, minimumAppVersion: "999.0.0"))

        #expect(model.minimumRequiredVersion == "999.0.0")
        #expect(model.isUpdateRequired)
        let persisted = await BackendUpdatePolicyStore(
            fileURL: root.appending(path: "updates/backend-requirements.json")
        ).snapshot()
        #expect(persisted.minimumVersionsByScope["remote-computer:lifecycle"] == "999.0.0")
    }

    @MainActor private func modelWithLegacyMinimum(_ version: String?, root: URL) -> AppModel {
        let defaults = UserDefaults.standard
        let key = "FiliconMinimumRequiredVersion"
        let previous = defaults.object(forKey: key)
        defaults.set(version, forKey: key)
        defer { defaults.set(previous, forKey: key) }
        return AppModel(applicationSupportRoot: root, bootstrapImmediately: false)
    }

    private func fixtureRelease() -> UpdateRelease {
        .init(
            version: "2.0.0", build: 20, publishedAt: .now, minimumSystemVersion: "14.0",
            artifact: .init(
                url: URL(string: "https://updates.example/Filicon.zip")!, format: .appZip,
                sha256: String(repeating: "a", count: 64), size: 10
            )
        )
    }
}
